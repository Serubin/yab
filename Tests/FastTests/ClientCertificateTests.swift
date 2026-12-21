import AppKit
import Security
import Testing
import WebKit
import YabCoreClient
@testable import Fast

@MainActor
@Suite(.serialized)
struct ClientCertificateTests {
    @Test func noWindowCannotPresentOrSelectAnIdentity() {
        var replies = 0
        ClientCertificates.choose(in: NSView(), host: "mtls.invalid", port: 443) { choice in
            guard case .withoutCertificate = choice else { Issue.record("expected withoutCertificate, got \(choice)"); return }
            replies += 1
        }
        #expect(replies == 1)
    }

    @Test func webKitClientChallengeGoesOnWithoutACertificateInsteadOfSilentlyDefaulted() {
        let view = WKWebView()
        let browser = Browser(windowID: UUID())
        defer { browser.dozing?.invalidate(); browser.stuck.timer?.invalidate(); browser.pressure?.cancel() }
        let space = URLProtectionSpace(host: "mtls.invalid", port: 443, protocol: "https", realm: nil,
                                       authenticationMethod: NSURLAuthenticationMethodClientCertificate)
        let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil,
            previousFailureCount: 0, failureResponse: nil, error: nil, sender: ClientCertificateSender())
        var replies = 0
        WebKitQuestions.authenticate(view, challenge, listener: browser) { disposition, credential in
            // No window to ask in: no certificate is sent, and the handshake goes on.
            #expect(disposition == .rejectProtectionSpace)
            #expect(credential == nil)
            replies += 1
        }
        #expect(replies == 1)
    }

    @Test func chromiumRejectsMissingOrMalformedCandidates() {
        let tab = Tab(shy: true), page = ChromiumPage(tab: tab)
        let values: [[String: JSONValue]] = [
            [:],
            ["host": .string("mtls.invalid"), "port": .number(443), "certificates": .array([])],
            ["host": .string("mtls.invalid"), "port": .number(443), "certificates": .array([.string("invalid")])],
            ["host": .string("mtls.invalid"), "port": .number(443), "certificates": .array([.string("YQ==")])],
            ["host": .string("mtls.invalid"), "port": .number(0), "certificates": .array([.string("YQ==")])]
        ]
        for value in values {
            var replies = 0
            page.receiveClientCertificate(value) { response in
                #expect(response["index"] == nil)
                replies += 1
            }
            #expect(replies == 1)
        }
    }

    @Test(.enabled("no test screen; the built-in one is off-limits") { await TestScreen.available })
    func aChoiceOnlyReachesRequestsThatAcceptIt() throws {
        let (x, y) = try (Fixture.x(), Fixture.y())
        let stage = try Stage(offering: [[x, y], [y]])
        defer { stage.close() }
        stage.ask(); stage.ask()
        #expect(stage.presented.count == 1)
        stage.answers[0](.chosen(x))
        #expect(stage.certificate(0) == Fixture.certificate(x))
        // The second request never offered X: it asks again among its own.
        #expect(stage.replies[1] == nil)
        try #require(stage.presented.count == 2)
        #expect(stage.presented[1].map(Fixture.certificate) == [Fixture.certificate(y)])
        stage.answers[1](.chosen(y))
        #expect(stage.certificate(1) == Fixture.certificate(y))
    }

    @Test(.enabled("no test screen; the built-in one is off-limits") { await TestScreen.available })
    func aChoiceMadeDuringAnotherLookupIsShared() throws {
        let x = try Fixture.x()
        let stage = try Stage(offering: [[x], [x]], holding: [1])
        defer { stage.close() }
        stage.ask(); stage.ask()
        stage.answers[0](.chosen(x))
        #expect(stage.certificate(0) == Fixture.certificate(x))
        #expect(stage.replies[1] == nil)
        stage.finishLookup(1)
        #expect(stage.certificate(1) == Fixture.certificate(x))
        #expect(stage.presented.count == 1)
    }

    @Test(.enabled("no test screen; the built-in one is off-limits") { await TestScreen.available })
    func aChoiceMadeDuringAnotherLookupSkipsARequestThatCannotUseIt() throws {
        let (x, y) = try (Fixture.x(), Fixture.y())
        let stage = try Stage(offering: [[x], [y]], holding: [1])
        defer { stage.close() }
        stage.ask(); stage.ask()
        stage.answers[0](.chosen(x))
        stage.finishLookup(1)
        #expect(stage.replies[1] == nil)
        try #require(stage.presented.count == 2)
        stage.answers[1](.chosen(y))
        #expect(stage.certificate(1) == Fixture.certificate(y))
    }

    @Test(.enabled("no test screen; the built-in one is off-limits") { await TestScreen.available })
    func aDismissedPickerAnswersEveryWaitingRequest() throws {
        let (x, y) = try (Fixture.x(), Fixture.y())
        let stage = try Stage(offering: [[x, y], [y], [y]], holding: [2])
        defer { stage.close() }
        stage.ask(); stage.ask(); stage.ask()
        stage.answers[0](.withoutCertificate)
        #expect(stage.withoutCertificate == [true, true, true])
        stage.finishLookup(2)
        #expect(stage.replyCounts == [1, 1, 1])
        #expect(stage.presented.count == 1)
    }
}

private final class ClientCertificateSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
    func performDefaultHandling(for challenge: URLAuthenticationChallenge) {}
    func rejectProtectionSpaceAndContinue(with challenge: URLAuthenticationChallenge) {}
}

/// A visible window and a scripted Keychain and picker, so requests can race.
@MainActor
private final class Stage {
    let window: NSWindow
    let view = NSView()
    var presented: [[SecIdentity]] = []
    var answers: [@MainActor (ClientCertificates.Choice) -> Void] = []
    var replies: [ClientCertificates.Choice?] = []
    private(set) var replyCounts: [Int] = []
    private var offering: [[SecIdentity]]
    private var holding: Set<Int>
    private var held: [Int: @MainActor ([SecIdentity]) -> Void] = [:]
    private var asked = 0

    init(offering: [[SecIdentity]], holding: Set<Int> = []) throws {
        let screen = try #require(TestScreen.screen)
        window = NSWindow(contentRect: NSRect(x: screen.visibleFrame.minX + 40, y: screen.visibleFrame.minY + 40,
                                              width: 400, height: 300),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFront(nil)
        self.offering = offering
        self.holding = holding
        var lookups = 0
        ClientCertificates.lookupInTests = { [unowned self] _, _, found in
            let index = lookups
            lookups += 1
            if self.holding.contains(index) { self.held[index] = found } else { found(self.offering[index]) }
        }
        ClientCertificates.presentInTests = { [unowned self] identities, answer in
            self.presented.append(identities)
            self.answers.append(answer)
        }
    }

    func ask() {
        let index = asked
        asked += 1
        replies.append(nil)
        replyCounts.append(0)
        ClientCertificates.choose(in: view, host: "Mtls.invalid", port: 443) { [unowned self] choice in
            self.replies[index] = choice
            self.replyCounts[index] += 1
        }
    }

    func finishLookup(_ index: Int) { held.removeValue(forKey: index)?(offering[index]) }

    func certificate(_ index: Int) -> Data? {
        guard case .chosen(let identity)? = replies[index] else { return nil }
        return Fixture.certificate(identity)
    }

    var withoutCertificate: [Bool] {
        replies.map { if case .withoutCertificate? = $0 { true } else { false } }
    }

    func close() {
        ClientCertificates.cancel(in: view)
        ClientCertificates.lookupInTests = nil
        ClientCertificates.presentInTests = nil
        window.orderOut(nil)
        window.contentView = nil
    }
}

/// Throwaway self-signed identities, imported in memory so the login Keychain stays untouched.
private enum Fixture {
    static func x() throws -> SecIdentity { try identity(xBlob) }
    static func y() throws -> SecIdentity { try identity(yBlob) }

    static func certificate(_ identity: SecIdentity) -> Data? { ClientCertificates.certificate(identity) }

    private static func identity(_ blob: String) throws -> SecIdentity {
        let options: [CFString: Any] = [kSecImportExportPassphrase: "yab", kSecImportToMemoryOnly: true]
        var items: CFArray?
        let status = SecPKCS12Import(try #require(Data(base64Encoded: blob)) as CFData, options as CFDictionary, &items)
        #expect(status == errSecSuccess)
        let item = try #require((items as? [[String: Any]])?.first)
        return try #require(item[kSecImportItemIdentity as String]) as! SecIdentity
    }

    private static let xBlob = "MIIDagIBAzCCAygGCSqGSIb3DQEHAaCCAxkEggMVMIIDETCCAgcGCSqGSIb3DQEHBqCCAfgwggH0AgEAMIIB7QYJKoZIhvcNAQcBMBwGCiqGSIb3DQEMAQYwDgQI+it25gmD8fwCAggAgIIBwCZ+zfZTqrl98dFKHOYZDhG1qfRRfxT1JviwXO6gjGtCDyGkyMusMPxaHlqmF5s35nbnEK/kmkCP7jq2vuGsUNgfBHDy2SqvQcbhc0fAloZPzH1thLG+Y5/G8LuCrS5OmvpyMh9Jon/QgmDe5ktoZELib1P4b/yg+bk9Y0OOuBzweQZawF6pYiHLBft39XYgOOIq7GYHS1vu5V5XKO++F/zf+q8HugqmLyWR5xRIryT83cvo5cggvkhBRw1jFWh7af53qYa5FuteRV7jyDvh41e+w7C8YIErRIHLoU/pi2FBsY2JT4SN3gxVqnLEXWT4efiNjscp2ovstjb/W8AWSekU4bCsHUivlfnlLJlUBv1hckdrYsKAaPdXXWGFkzkNkUGTu2iZmHFfxLGMTiFDYplrPC6KjAib5hA5Of/Zc5lGqPtJsSUJJyPitXYUyC/iA06H/Im+tl8mwpwgWRkj06n4VXWp+SznI/OIxmV2oYmQoHuOjTJQCJAaJp2zTBh9Dzyz2ZEbwKkNsgkfPMybTELPJmLy+A4YWrAageC6GgmVL/1X+56xeNUCr9Pyi09NPCAn5dasKfmFvGk2VhGcaDAwggECBgkqhkiG9w0BBwGggfQEgfEwge4wgesGCyqGSIb3DQEMCgECoIG0MIGxMBwGCiqGSIb3DQEMAQMwDgQIjrus6pSZ2VUCAggABIGQrTsEWL2/ML+gaEmNyxMVmGZNqusCKY95MW4YzADC4JdPWDZLh0qfkSTjjeZwB1HR7nlVR45iOvcZ5JNVPKS3yY3scYwvPb3deSYc7cBauCaUXGPa4yiUeYGQs0XDU3xlJPEIJDGk7IQLM35udTlrNNeedgavmoCHlrnrZYUuqGnsw3q30q4Is8tbYRaA0fDMMSUwIwYJKoZIhvcNAQkVMRYEFA9EjfaPiMmB0s5lvz0qVpFLrHA0MDkwITAJBgUrDgMCGgUABBRb240lZVBz/MaB1pIQ7GmnHIGZkAQQiEVWb2oZ81PU1IkJ/wSfnQICCAA="
    private static let yBlob = "MIIDagIBAzCCAygGCSqGSIb3DQEHAaCCAxkEggMVMIIDETCCAgcGCSqGSIb3DQEHBqCCAfgwggH0AgEAMIIB7QYJKoZIhvcNAQcBMBwGCiqGSIb3DQEMAQYwDgQIWClIoiiQPl0CAggAgIIBwEkCOV75M10A9CmeLTImsg9FhrLk8k048YK4FleVT9y6vmaROyjd3T97iXHIqO3/+vT/OybqgYkR81nrveB9xV7UvFVPDMGBoeJvbg9zL2HF4hom7TKE460kusJmJQcYr9+LKkUSUWYMnIaoqEit6QI2C8lFN98Hk9YdO3bZscM11P/yFX8Ig3EJ9Iuvs/43JcJW0wtMjUL7ShwEn337kg+m3AeEQUC0DcI1/xmfL6pHfhCFJwyCs8on583OWJ+U7AF6CXpP9SXinarH69Q/Mt4K0vw0RfB82223Ie1oVMYeSzOA5cA20cqPGw1VV+S8UOQmNuI/uIKuW1FSM0kMBt9vU13samKCSJHq7uIwLeFxNy2mP3z8vf+4uss7qGdCirQYd8beKAl8NRQVFEKO9ggtNcB4cAv7poU3uyh1AT53QOE7afhjFMu8DjFJNTxkBNf1CJ/iyRlvgcdPLAtrNQErCFdryVDpHsQF4tT0i5uNd7SXuqaTdQHKtoDDgRIECjFDlE77gx5OdjqdBfBY2EakwsXWU+2o1UR+WvUCITkXSVts7utkvAt/OaCfS42jCFwo02PjNCfU/JHvd8jbh9owggECBgkqhkiG9w0BBwGggfQEgfEwge4wgesGCyqGSIb3DQEMCgECoIG0MIGxMBwGCiqGSIb3DQEMAQMwDgQIM/rV3NKRc9ACAggABIGQcLNzx5yJTUHomYRAJBgVJoQHPbKrUnNsRZHU+cXb+Y5gFeO9Btm0w9N5w7l+6CbIDARcIcoYK1TsRXJ0LfrTfbmOQS+1QO5sSYEDtG+0ksmYBDa6e6xOFi1lHsJIM1VSEu8CdPfBk2IgWXH1RfkNyArFu/Qw7Sj/Qadk84t1+7uqWEDFwORGeNKIl3EQC8LsMSUwIwYJKoZIhvcNAQkVMRYEFGMRHs7+bOb2xi1FY4u1dYrbyi3DMDkwITAJBgUrDgMCGgUABBTBA96VR3WJ98P0D7JNeSdvCWYPiQQQE5Wp0+PLvWX1mTD25YNRvgICCAA="
}
