import AppKit
import Network
import Testing
import WebKit
@testable import Fast

// Issue #1157: a download whose link answered 302 from one origin to another
// (every GitHub release asset) never started, and the server saw no request
// for the address it pointed at, while the same-origin redirect downloaded
// fine. Nothing in the suite ran that hop through a page, so these do: the
// redirect is followed, the other origin serves the file, and its bytes are
// the file's. The second test pins the response policy's order, a 3xx is a
// redirect before it is a file, even when it carries an attachment.
@MainActor @Suite(.serialized)
struct DownloadRedirectTests {
    /// One origin with two answers: a 302 to another origin's `/file.bin`,
    /// and the file itself, as an attachment.
    final class Origin: @unchecked Sendable {
        static let body = Data(repeating: 0x5A, count: 64 << 10)
        private let listener: NWListener
        private let queue = DispatchQueue(label: "download-redirect-origin")
        private let lock = NSLock()
        private var connections: [NWConnection] = []
        private var paths: [String] = []
        private let redirect: URL?
        private(set) var port: UInt16 = 0

        init(redirectingTo redirect: URL? = nil) throws {
            self.redirect = redirect
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: 0)!)
            listener = try NWListener(using: parameters)
            let ready = DispatchSemaphore(value: 0)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready, .failed: ready.signal()
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return connection.cancel() }
                lock.lock(); connections.append(connection); lock.unlock()
                connection.start(queue: queue)
                read(connection, Data())
            }
            listener.start(queue: queue)
            guard ready.wait(timeout: .now() + 10) == .success, let assigned = listener.port else {
                listener.cancel()
                throw URLError(.cannotConnectToHost)
            }
            port = assigned.rawValue
        }

        /// A different port is a different origin, and needs no name looked up.
        func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

        /// What this origin was asked for, in order.
        var requested: [String] { lock.withLock { paths } }

        func stop() {
            listener.cancel()
            lock.lock(); connections.forEach { $0.cancel() }; connections.removeAll(); lock.unlock()
        }

        private func read(_ connection: NWConnection, _ so: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] bytes, _, finished, error in
                guard let self else { return }
                var data = so
                if let bytes { data.append(bytes) }
                guard let end = data.range(of: Data("\r\n\r\n".utf8)),
                      let head = String(data: data[..<end.lowerBound], encoding: .utf8) else {
                    if !finished, error == nil { read(connection, data) } else { connection.cancel() }
                    return
                }
                let path = head.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                lock.lock(); paths.append(path); lock.unlock()
                answer(connection, path: path)
            }
        }

        private func answer(_ connection: NWConnection, path: String) {
            if path.hasPrefix("/file") {
                let response = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n"
                    + "Content-Length: \(Self.body.count)\r\nContent-Disposition: attachment; filename=\"test.bin\"\r\n"
                    + "Connection: close\r\n\r\n"
                connection.send(content: Data(response.utf8) + Self.body,
                                completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            guard let redirect, path.hasPrefix("/start") else {
                let response = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            let response = "HTTP/1.1 302 Found\r\nLocation: \(redirect.absoluteString)\r\n"
                + "Content-Type: application/octet-stream\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    /// Stands where Browser does: decides the response with the policy the
    /// window uses, owns the download it becomes, and names the file.
    private final class Listener: NSObject, PageEvents, PageDownloadEvents {
        let folder: URL
        var download: (any PageDownload)?
        var response: URLResponse?
        var name: String?
        var destination: URL?
        var finished = false
        var failure: Error?

        init(folder: URL) { self.folder = folder }

        func page(_ page: any PageHandle, navigation event: PageNavigationEvent) { }

        func page(_ page: any PageHandle, decide response: PageDocumentResponse,
                  reply: @escaping @MainActor (PagePolicy) -> Void) {
            reply(PageResponsePolicy.decide(response.response, canShowMIMEType: response.canShowMIMEType))
        }

        func page(_ page: any PageHandle, became download: any PageDownload, isMainFrame: Bool) {
            self.download = download
            download.downloadEvents = self
        }

        func download(_ download: any PageDownload, decideDestinationUsing response: URLResponse,
                      suggestedFilename: String, completionHandler: @escaping @MainActor (URL?) -> Void) {
            self.download = download
            self.response = response
            self.name = suggestedFilename
            let file = folder.appendingPathComponent(suggestedFilename)
            destination = file
            completionHandler(file)
        }

        func downloadDidFinish(_ download: any PageDownload) { finished = true }

        func download(_ download: any PageDownload, didFailWithError error: Error, resumeData: Data?) {
            failure = error
        }
    }

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("redirect-download-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func aRedirectToAnotherOriginsAttachmentAsksForTheAddressItPointsAt() async throws {
        let files = try Origin(), link = try Origin(redirectingTo: files.url("/file.bin"))
        let folder = try folder()
        defer { files.stop(); link.stop(); try? FileManager.default.removeItem(at: folder) }
        let view = PageView(frame: .zero, configuration: WKWebViewConfiguration())
        let listener = Listener(folder: folder)
        view.events = listener
        defer { view.stopLoading(); view.events = nil }
        view.navigate(to: URLRequest(url: link.url("/start")))
        for _ in 0..<1500 where !listener.finished && listener.failure == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(listener.failure == nil)
        try #require(listener.finished)
        // The hop was taken: the other origin has the file's own request.
        #expect(link.requested == ["/start"])
        #expect(files.requested == ["/file.bin"])
        // And the file is the redirect target's, under the name it gave.
        #expect(listener.response?.url == files.url("/file.bin"))
        #expect(listener.name == "test.bin")
        let file = try #require(listener.destination)
        #expect(try Data(contentsOf: file) == Origin.body)
    }

    // The guard itself, as the order the policy checks in: a 3xx is a
    // redirect before it is a file, even when it carries an attachment.
    @Test func aRedirectIsFollowedBeforeItsHeadersAreReadAsAFile() throws {
        let hop = try #require(URL(string: "http://127.0.0.1:8765/xredir"))
        let target = try #require(URL(string: "http://localhost:8765/file.bin"))
        let headers = ["Content-Type": "application/octet-stream", "Content-Disposition": "attachment; filename=test.bin"]
        let redirect = try #require(HTTPURLResponse(url: hop, statusCode: 302, httpVersion: "HTTP/1.1",
                                                    headerFields: headers.merging(["Location": target.absoluteString]) { $1 }))
        #expect(PageResponsePolicy.decide(redirect, canShowMIMEType: false) == .allow)
        #expect(PageResponsePolicy.decide(redirect, canShowMIMEType: true) == .allow)
        // The response the redirect leads to is the file.
        let file = try #require(HTTPURLResponse(url: target, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers))
        #expect(PageResponsePolicy.decide(file, canShowMIMEType: false) == .download)
    }
}
