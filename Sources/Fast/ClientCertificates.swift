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

    /// One request for a certificate, answered on its own.
    private final class Member {
        var reply: ((Choice) -> Void)?
        var group: ClientCertificates?
        /// Nil while the Keychain lookup runs.
        var identities: [SecIdentity]?
        var certificates: Set<Data> = []
        init(_ reply: @escaping (Choice) -> Void) { self.reply = reply }
    }

    /// The group with its picker open, per window.
    private static var pending: [ObjectIdentifier: ClientCertificates] = [:]
    /// Every group with a request not yet answered, so a cancel or a window close reaches it.
    private static var groups: [ClientCertificates] = []
    /// Replaces the Keychain lookup: call `found` with the identities, now or later.
    static var lookupInTests: ((_ issuers: [Data], _ candidates: [Data]?, _ found: @escaping @MainActor ([SecIdentity]) -> Void) -> Void)?
    /// Replaces the sheet: call `answer` as the person would.
    static var presentInTests: ((_ identities: [SecIdentity], _ answer: @escaping @MainActor (Choice) -> Void) -> Void)?
    private var panel: SFChooseIdentityPanel?
    private weak var parent: NSWindow?
    private weak var owner: NSView?
    private var closed: NSObjectProtocol?
    private var endpoint = ""
    private var message = ""
    private var members: [Member] = []
    private var picking = false
    private var answered = false
    /// The identity the person picked, kept for requests still looking it up.
    private var chosen: (identity: SecIdentity, certificate: Data)?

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
        // A page opens several connections at once: they join one group before any lookup starts.
        let group = openGroup(window: window, view: view, endpoint: "\(host.lowercased()):\(port)",
                              message: "Choose a certificate to sign in to \(host):\(port).")
        let member = Member(reply)
        member.group = group
        group.members.append(member)
        let found: @MainActor ([SecIdentity]) -> Void = { identities in member.group?.lookupFinished(member, identities) }
        if let lookup = lookupInTests { lookup(issuers, candidates, found); return }
        DispatchQueue.global(qos: .userInitiated).async {
            // Chromium already pruned its candidates. Do not apply another
            // engine's trust policy and accidentally hide an accepted identity.
            let identities = Self.identities(issuers: issuers, checkingPolicy: candidates == nil).filter { identity in
                guard let candidates else { return true }
                return Self.certificate(identity).map(candidates.contains) ?? false
            }
            DispatchQueue.main.async { found(identities) }
        }
    }

    static func cancel(in view: NSView) {
        for group in groups where group.owner === view { group.replyAll(.abandoned) }
    }

    private static func openGroup(window: NSWindow, view: NSView, endpoint: String, message: String) -> ClientCertificates {
        if let open = groups.first(where: { !$0.answered && $0.parent === window && $0.owner === view && $0.endpoint == endpoint }) {
            return open
        }
        let group = ClientCertificates()
        group.parent = window
        group.owner = view
        group.endpoint = endpoint
        group.message = message
        group.closed = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
            object: window, queue: .main) { [weak group] _ in
                MainActor.assumeIsolated { group?.replyAll(.abandoned) }
            }
        groups.append(group)
        return group
    }

    private func lookupFinished(_ member: Member, _ found: [SecIdentity]) {
        // Already answered: the group was dismissed, cancelled or closed while this lookup ran.
        guard members.contains(where: { $0 === member }) else { return }
        guard let owner, let parent else { release(member, .abandoned); return }
        var identities: [SecIdentity] = []
        var certificates: Set<Data> = []
        for identity in found {
            if let certificate = Self.certificate(identity), certificates.insert(certificate).inserted { identities.append(identity) }
        }
        // Nothing to offer never touches a picker another request has open.
        guard owner.window === parent, parent.isVisible, !owner.isHiddenOrHasHiddenAncestor,
              !identities.isEmpty else { release(member, .withoutCertificate); return }
        member.identities = identities
        member.certificates = certificates
        if let chosen {
            if certificates.contains(chosen.certificate) { release(member, .chosen(chosen.identity)) } else { regroup(member) }
        } else if !picking {
            present(identities)
        }
    }

    /// A choice reaches only the requests that offered it; the rest ask again among their own.
    private func regroup(_ member: Member) {
        members.removeAll { $0 === member }
        retireIfEmpty()
        guard let parent, let owner, let identities = member.identities else { release(member, .abandoned); return }
        let group = Self.openGroup(window: parent, view: owner, endpoint: endpoint, message: message)
        member.group = group
        group.members.append(member)
        if !group.picking { group.present(identities) }
    }

    private func present(_ identities: [SecIdentity]) {
        guard let parent else { return }
        picking = true
        let key = ObjectIdentifier(parent)
        // One sheet per window: another page's or server's picker gives way.
        Self.pending[key]?.replyAll(.withoutCertificate)
        Self.pending[key] = self
        if let present = Self.presentInTests {
            present(identities) { [weak self] choice in self?.answer(choice) }
            return
        }
        let panel = SFChooseIdentityPanel()
        self.panel = panel
        // After the sheet that just ended has gone.
        DispatchQueue.main.async { [self] in
            guard !answered, Self.pending[key] === self else { return }
            panel.setPolicies(SecPolicyCreateSSL(false, nil))
            panel.beginSheet(for: parent, modalDelegate: self,
                didEnd: #selector(ClientCertificates.didEnd(_:returnCode:contextInfo:)), contextInfo: nil,
                identities: identities, message: message)
        }
    }

    @objc private func didEnd(_ sheet: NSWindow, returnCode: Int, contextInfo: UnsafeMutableRawPointer?) {
        guard returnCode == NSApplication.ModalResponse.OK.rawValue,
              let identity = panel?.identity()?.takeUnretainedValue() else { answer(.withoutCertificate); return }
        answer(.chosen(identity))
    }

    private func answer(_ choice: Choice) {
        guard !answered, !members.isEmpty else { return }
        var picked: (identity: SecIdentity, certificate: Data)?
        if case .chosen(let identity) = choice, let certificate = Self.certificate(identity) { picked = (identity, certificate) }
        guard let picked else {
            if case .chosen = choice { replyAll(.withoutCertificate) } else { replyAll(choice) }
            return
        }
        answered = true
        closeSheet()
        chosen = picked
        // Requests still looking decide when their lookup ends.
        for member in members where member.identities != nil {
            if member.certificates.contains(picked.certificate) { release(member, .chosen(picked.identity)) } else { regroup(member) }
        }
        retireIfEmpty()
    }

    /// Answers every request in the group, those still looking included.
    private func replyAll(_ choice: Choice) {
        guard !members.isEmpty else { return }
        answered = true
        closeSheet()
        let all = members
        members = []
        retireIfEmpty()
        for member in all {
            let reply = member.reply
            member.reply = nil
            member.group = nil
            reply?(choice)
        }
    }

    private func release(_ member: Member, _ choice: Choice) {
        members.removeAll { $0 === member }
        member.group = nil
        let reply = member.reply
        member.reply = nil
        retireIfEmpty()
        reply?(choice)
    }

    private func retireIfEmpty() {
        guard members.isEmpty else { return }
        closeSheet()
        if let closed { NotificationCenter.default.removeObserver(closed); self.closed = nil }
        Self.groups.removeAll { $0 === self }
    }

    private func closeSheet() {
        Self.pending = Self.pending.filter { $0.value !== self }
        guard let panel else { return }
        if let parent, panel.sheetParent != nil { parent.endSheet(panel) }
        panel.orderOut(nil)
    }
}
