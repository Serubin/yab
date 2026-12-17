import AppKit
import Security
import SecurityInterface

/// Private keys stay in Keychain (WebKit) or Chromium. Only the person's
/// selection of one of the server's candidates crosses the engine boundary.
@MainActor
final class ClientCertificates: NSObject {
    /// How a server's request for a client certificate was answered.
    enum Choice {
        /// The person picked this identity.
        case chosen(SecIdentity)
        /// No certificate: nothing matched, no one could be asked, or the person dismissed the picker.
        case withoutCertificate
        /// The page or its window went away while asking.
        case abandoned
    }

    private static var pending: [ObjectIdentifier: ClientCertificates] = [:]
    /// Requests still reading the Keychain, so a cancel or a window close reaches them too.
    private static var looking: Set<ClientCertificates> = []
    private let panel = SFChooseIdentityPanel()
    private weak var parent: NSWindow?
    private weak var owner: NSView?
    private var closed: NSObjectProtocol?
    private var endpoint = ""
    private var replies: [(Choice) -> Void] = []

    nonisolated static func identities(issuers: [Data] = [], checkingPolicy: Bool = true) -> [SecIdentity] {
        var query: [CFString: Any] = [kSecClass: kSecClassIdentity,
                                     kSecReturnRef: true, kSecMatchLimit: kSecMatchLimitAll]
        if checkingPolicy { query[kSecMatchPolicy] = SecPolicyCreateSSL(false, nil) }
        if !issuers.isEmpty { query[kSecMatchIssuers] = issuers }
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return [] }
        return (result as? [SecIdentity]) ?? []
    }

    nonisolated static func certificate(_ identity: SecIdentity) -> Data? {
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else { return nil }
        return SecCertificateCopyData(certificate) as Data
    }

    static func choose(in view: NSView, host: String, port: Int, issuers: [Data] = [],
                       candidates: [Data]? = nil, reply: @escaping (Choice) -> Void) {
        // A hidden/background page cannot put up an unowned authentication dialog.
        guard let window = view.window, window.isVisible, !view.isHiddenOrHasHiddenAncestor, !host.isEmpty else {
            reply(.withoutCertificate); return
        }
        let endpoint = "\(host.lowercased()):\(port)"
        let request = ClientCertificates()
        request.parent = window
        request.owner = view
        request.endpoint = endpoint
        request.replies = [reply]
        request.closed = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
            object: window, queue: .main) { [weak request] _ in
                MainActor.assumeIsolated { request?.finish(.abandoned) }
            }
        looking.insert(request)
        DispatchQueue.global(qos: .userInitiated).async {
            // Chromium already pruned its candidates. Do not apply another
            // engine's trust policy and accidentally hide an accepted identity.
            let identities = Self.identities(issuers: issuers, checkingPolicy: candidates == nil).filter { identity in
                guard let candidates else { return true }
                return Self.certificate(identity).map(candidates.contains) ?? false
            }
            DispatchQueue.main.async {
                // No longer looking: a cancel or the window closing has already answered.
                guard looking.remove(request) != nil else { return }
                // Nothing to offer never touches a picker another request has open.
                guard view.window === window, window.isVisible, !view.isHiddenOrHasHiddenAncestor,
                      !identities.isEmpty else { request.finish(.withoutCertificate); return }
                let key = ObjectIdentifier(window)
                // A page opens several connections at once, each asking: one picker answers them all.
                if let open = pending[key], open.owner === view, open.endpoint == endpoint {
                    open.replies.append(reply)
                    if let closed = request.closed { NotificationCenter.default.removeObserver(closed) }
                    return
                }
                pending[key]?.finish(.withoutCertificate)
                pending[key] = request
                request.panel.setPolicies(SecPolicyCreateSSL(false, nil))
                request.panel.beginSheet(for: window, modalDelegate: request,
                    didEnd: #selector(ClientCertificates.didEnd(_:returnCode:contextInfo:)), contextInfo: nil,
                    identities: identities, message: "Choose a certificate to sign in to \(host):\(port).")
            }
        }
    }

    static func cancel(in view: NSView) {
        for request in Array(pending.values) + looking where request.owner === view { request.finish(.abandoned) }
    }

    @objc private func didEnd(_ sheet: NSWindow, returnCode: Int, contextInfo: UnsafeMutableRawPointer?) {
        guard returnCode == NSApplication.ModalResponse.OK.rawValue,
              let identity = panel.identity()?.takeUnretainedValue() else { finish(.withoutCertificate); return }
        finish(.chosen(identity))
    }

    private func finish(_ choice: Choice) {
        guard !replies.isEmpty else { return }
        let waiting = replies
        replies = []
        Self.looking.remove(self)
        if let closed { NotificationCenter.default.removeObserver(closed); self.closed = nil }
        if let parent {
            if Self.pending[ObjectIdentifier(parent)] === self { Self.pending.removeValue(forKey: ObjectIdentifier(parent)) }
            if panel.sheetParent != nil { parent.endSheet(panel) }
        }
        panel.orderOut(nil)
        waiting.forEach { $0(choice) }
    }
}
