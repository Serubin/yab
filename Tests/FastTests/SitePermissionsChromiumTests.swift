import Foundation
import Testing
import YabCoreClient
@testable import Fast

@Suite(.serialized)
struct SitePermissionsChromiumTests {
    /// A write of anything to the settings (a window frame, a scroll) reads
    /// them once and stops there when no answer a site was given changed.
    @Test @MainActor func anUnrelatedWriteSaysNothingAgain() {
        let before: [String: Any] = ["notifications.https://example.test": true, "window.frame": "1 2 3 4"]
        var after = before
        after["window.frame"] = "5 6 7 8"
        let said = ChromiumPermissions.wanted(before)
        #expect(!ChromiumPermissions.due(ChromiumPermissions.wanted(after), after: said))
        after["notifications.https://example.test"] = false
        #expect(ChromiumPermissions.due(ChromiumPermissions.wanted(after), after: said))
        // Nothing said yet to this helper: everything is due.
        #expect(ChromiumPermissions.due(said, after: nil))
    }

    /// A call allowed on this visit (register 2319): Chromium holds the
    /// camera and the microphone for the site while the visit lasts, as
    /// Chrome's "Allow this time", so the page lists and picks its speakers.
    /// A remembered no is never turned into a yes, and nothing is held once
    /// the visit is over.
    @Test @MainActor func aVisitsYesIsHeldInChromiumWhileItLasts() {
        let remembered = ChromiumPermissions.wanted(["capture.https://zoom.test:443|0": false])
        let goal = ChromiumPermissions.goal("Default", remembered: remembered,
            visits: [("https://meet.google.com:443", [.cameraAndMicrophone]), ("https://zoom.test:443", [.microphone, .camera])])
        #expect(goal["https://meet.google.com|camera"] == "allow")
        #expect(goal["https://meet.google.com|microphone"] == "allow")
        #expect(remembered["https://zoom.test|camera"] == "block" && goal["https://zoom.test|camera"] == "block")
        #expect(goal["https://zoom.test|microphone"] == "allow")
        let over = ChromiumPermissions.goal("Default", remembered: remembered, visits: [])
        #expect(over["https://meet.google.com|microphone"] == nil)
        #expect(ChromiumPermissions.changes(from: goal, to: over).contains { $0.origin == "https://meet.google.com" && $0.value == "default" })
    }

    /// A private profile's goal holds only its own live visit grants, never
    /// remembered site answers from normal browsing, and clears them back to
    /// default when the visit ends.
    @Test @MainActor func privateProfileGoalUsesOnlyVisitGrants() {
        let remembered = ChromiumPermissions.wanted([
            "capture.https://normal.test:443|0": true,
            "notifications.https://chat.test:443": true,
        ])
        let goal = ChromiumPermissions.goal("private-test", privateMode: true, remembered: remembered,
            visits: [("https://meet.google.com:443", [.cameraAndMicrophone])])
        #expect(goal == [
            "https://meet.google.com|camera": "allow",
            "https://meet.google.com|microphone": "allow",
        ])
        let over = ChromiumPermissions.goal("private-test", privateMode: true, remembered: remembered, visits: [])
        #expect(over.isEmpty)
        let diff = ChromiumPermissions.changes(from: goal, to: over)
        #expect(diff.map(\.kind) == ["camera", "microphone"])
        #expect(diff.allSatisfy { $0.origin == "https://meet.google.com" && $0.value == "default" })
    }

    @Test @MainActor func keepsOnPrivateTabIgnoresRememberedStore() {
        let host = "private-keeps-\(UUID().uuidString.lowercased()).invalid"
        let origin = PageOrigin(scheme: "https", host: host, port: 443)
        let site = Browser.origin(scheme: "https", host: host, port: 443)
        let tab = Tab(shy: true, bench: true, factory: .webKitOnly)
        tab.restore(url: URL(string: "https://\(host)/call")!, title: "Call")
        Store.settings.set(true, forKey: Browser.captureKey(site, .camera))
        defer {
            Store.settings.removeObject(forKey: Browser.captureKey(site, .camera))
            Browser.forgetVisit(tab)
            tab.close()
        }
        let question: [String: JSONValue] = ["kind": .string("capture"), "camera": .bool(true)]
        #expect(!ChromiumPermissions.keeps(question, origin: origin, tab: tab))
        Browser.allowThisVisit(tab, site, .camera)
        #expect(ChromiumPermissions.keeps(question, origin: origin, tab: tab))
    }

    /// Greptile P1 regression: if a private tab navigates away while its Allow
    /// permission.set request is still in flight (with a concurrent sync also
    /// arriving mid-flight), writes stay serialized and Chromium still receives
    /// the "default" reset once the Allow reply completes.
    @Test @MainActor func privateGrantResetsWhenNavigatingDuringPendingAllow() async {
        for fireConcurrentSync in [false, true] {
            let client = NSObject()
            let host = "private-race-\(UUID().uuidString.lowercased()).invalid"
            let site = Browser.origin(scheme: "https", host: host, port: 443)
            let factory = PageEngineFactory(kinds: [.chromium]) { tab, _ in ChromiumPage(tab: tab) }
            let tab = Tab(shy: true, bench: true, engine: .chromium, factory: factory)
            tab.restore(url: URL(string: "https://\(host)/record")!, title: "Record")
            guard let page = tab.page as? ChromiumPage else { Issue.record("Chromium page missing"); return }
            let profile = page.profile
            defer {
                ChromiumPermissions.resetForTests()
                Browser.forgetVisit(tab)
                tab.close()
                ChromiumPrivateProfiles.release(tab)
            }

            ChromiumPermissions.registerForTests(profile, privateMode: true, client: client)

            var sent: [[(origin: String, kind: String, value: String)]] = []
            var allowReply: CheckedContinuation<Bool, Never>?
            var allowStarted: CheckedContinuation<Void, Never>?
            ChromiumPermissions.sendInTests = { sentProfile, entries in
                #expect(sentProfile == profile)
                sent.append(entries)
                if sent.count == 1 {
                    allowStarted?.resume()
                    allowStarted = nil
                    return await withCheckedContinuation { continuation in
                        allowReply = continuation
                    }
                }
                return true
            }

            Browser.allowThisVisit(tab, site, .cameraAndMicrophone)
            let started = Task { @MainActor in
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if !sent.isEmpty { continuation.resume() }
                    else { allowStarted = continuation }
                }
            }
            let firstSync = Task { @MainActor in
                await ChromiumPermissions.syncForTests(profile, client: client)
            }
            await started.value
            #expect(sent.count == 1)

            // Leave the site while the initial Allow request is still pending.
            tab.restore(url: URL(string: "https://other-\(host)/")!, title: "Other")
            Browser.visitMoved(tab)

            let secondSync: Task<Bool, Never>? = fireConcurrentSync
                ? Task { @MainActor in await ChromiumPermissions.syncForTests(profile, client: client) }
                : nil
            await Task.yield()
            await Task.yield()
            // No second write may race ahead of the pending Allow.
            #expect(sent.count == 1)

            // Complete the held Allow reply: Chromium must immediately receive a reset.
            #expect(allowReply != nil)
            allowReply?.resume(returning: true)
            allowReply = nil
            #expect(await firstSync.value)
            if let secondSync { #expect(await secondSync.value) }

            #expect(sent.count == 2)
            #expect(sent[0].map(\.kind) == ["camera", "microphone"])
            #expect(sent[0].allSatisfy { $0.origin == "https://\(host)" && $0.value == "allow" })
            #expect(sent[1].map(\.kind) == ["camera", "microphone"])
            #expect(sent[1].allSatisfy { $0.origin == "https://\(host)" && $0.value == "default" })

            // Converged: a follow-up sync sends nothing further.
            #expect(await ChromiumPermissions.syncForTests(profile, client: client))
            #expect(sent.count == 2)
        }
    }
}
