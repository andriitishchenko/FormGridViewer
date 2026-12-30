#if os(macOS)
import CryptoKit
import FormGridCore
import Foundation
import Network
import SystemConfiguration

/// Serves the camera page to browsers on the local network over HTTPS. The page and its WebSocket share one port,
/// because a browser remembers an accepted certificate per port.
public final class WebServer: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case stopped
        case running(Address)
        case failed(String)
    }

    public struct Address: Equatable, Sendable {
        public var page: URL
        /// The same page with the code, for a QR code. Browsers never send the part after `#`.
        public var invitation: URL
        /// Root certificate to install on phones. A public file without the key.
        public var certificate: URL
        /// SHA-256 of that certificate.
        public var fingerprint: String
    }

    public static let defaultPort: UInt16 = 8443
    private static let maxConnections = 32

    private let queue = DispatchQueue(label: "formgrid.web", qos: .userInitiated)
    /// Files and `openssl` take a while, and `queue` has to answer new phones.
    private let certificates = DispatchQueue(label: "formgrid.web-certificates", qos: .utility)
    private let port: NWEndpoint.Port
    private let page: Data
    /// Changes with every change of the page, so an open page notices that it is old.
    private let pageVersion: String
    private let code: PairingCode
    private let hub: HubServer
    private let folder: URL
    private let findHosts: @Sendable () -> [String]
    private let onState: @Sendable (State) -> Void

    private var isRunning = false
    private var listener: NWListener?
    /// The old listener is on its way out and still holds the port.
    private var isClosing = false
    private var isPreparing = false
    private var needsRefresh = false
    /// What the next listener has to use.
    private var wanted: (identity: sec_identity_t, hosts: [String])?
    /// Certificate the listener uses.
    private var served: Data?
    private var authority: WebAuthority?
    private var connections: [ObjectIdentifier: WebConnection] = [:]
    private var pathMonitor: NWPathMonitor?
    private var timer: DispatchSourceTimer?

    /// `onState` runs on an internal queue.
    public convenience init(page: Data, folder: URL, code: PairingCode, hub: HubServer,
                            onState: @escaping @Sendable (State) -> Void) {
        self.init(page: page, folder: folder, code: code, hub: hub, port: Self.defaultPort, findHosts: { LocalHosts.current() }, onState: onState)
    }

    init(page: Data, folder: URL, code: PairingCode, hub: HubServer, port: UInt16, findHosts: @escaping @Sendable () -> [String],
         onState: @escaping @Sendable (State) -> Void) {
        let version = SHA256.hash(data: page).prefix(6).map { String(format: "%02x", $0) }.joined()
        pageVersion = version
        self.page = Data(String(decoding: page, as: UTF8.self).replacingOccurrences(of: "PAGE_VERSION", with: version).utf8)
        self.folder = folder
        self.code = code
        self.hub = hub
        self.port = NWEndpoint.Port(rawValue: port) ?? .any
        self.findHosts = findHosts
        self.onState = onState
    }

    public func start() {
        queue.async { [self] in
            guard !isRunning else { return }
            isRunning = true
            // The first update comes right away and starts the listener.
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] _ in self?.refresh() }
            monitor.start(queue: queue)
            pathMonitor = monitor
            // Rotation also has to happen when the app stays open for weeks.
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 3600, repeating: 3600)
            timer.setEventHandler { [weak self] in self?.refresh() }
            timer.resume()
            self.timer = timer
        }
    }

    public func stop() {
        queue.async { [self] in
            guard isRunning else { return }
            isRunning = false
            pathMonitor?.cancel()
            timer?.cancel()
            wanted = nil
            served = nil
            closeListener()
            connections.values.forEach { $0.cancel() }
            onState(.stopped)
        }
    }

    /// Runs the regular check now.
    func check() { queue.async { self.refresh() } }

    private struct Prepared: Sendable {
        var hosts: [String]
        var authority: WebAuthority
        var certificate: WebCertificate
    }

    /// Checks addresses and certificate, and starts the listener again if either needs it.
    private func refresh() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard isRunning else { return }
        // One check at a time; whatever changed meanwhile is looked at right after it.
        guard !isPreparing else { return needsRefresh = true }
        isPreparing = true
        certificates.async { [weak self, folder, publicCertificate, findHosts] in
            let result = Result { try Self.prepare(in: folder, publicCertificate: publicCertificate, hosts: findHosts()) }
            self?.queue.async { [weak self] in
                guard let self else { return }
                isPreparing = false
                if isRunning {
                    do { try use(result.get()) } catch { fail(error) }
                }
                if needsRefresh {
                    needsRefresh = false
                    refresh()
                }
            }
        }
    }

    private static func prepare(in folder: URL, publicCertificate: URL, hosts: [String]) throws -> Prepared {
        let now = Date()
        let authority = try WebAuthority.load(from: folder.appending(path: "web-authority.json"), now: now)
        let certificate = try WebCertificate.load(from: folder.appending(path: "web-certificate.json"),
                                                  authority: authority, hosts: hosts, now: now)
        if (try? Data(contentsOf: publicCertificate)) != authority.certificate {
            try authority.certificate.write(to: publicCertificate, options: .atomic)
        }
        return Prepared(hosts: hosts, authority: authority, certificate: certificate)
    }

    private func use(_ prepared: Prepared) throws {
        authority = prepared.authority
        if prepared.certificate.certificate == served, listener != nil { return report(prepared.hosts) }
        // Browsers need the root as well, to see who signed the certificate.
        guard let identity = prepared.certificate.identity, let root = prepared.authority.secCertificate,
              let created = sec_identity_create_with_certificates(identity, [root] as CFArray) else {
            throw MediaError("The certificate is not usable")
        }
        served = prepared.certificate.certificate
        wanted = (created, prepared.hosts)
        closeListener()
        listen()
    }

    /// The port is free only after the old listener is gone; then `listen` runs again. Open connections are not affected.
    private func closeListener() {
        guard let old = listener else { return }
        listener = nil
        isClosing = true
        old.newConnectionHandler = nil
        old.stateUpdateHandler = { [weak self] state in
            guard case .cancelled = state, let self else { return }
            isClosing = false
            listen()
        }
        old.cancel()
    }

    private func listen() {
        guard isRunning, !isClosing, listener == nil, let (identity, hosts) = wanted else { return }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        // Without this browsers choose HTTP/2.
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        do {
            let listener = try NWListener(using: parameters, on: port)
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready: report(hosts)
                case .waiting(let error), .failed(let error): fail(error)
                default: break
                }
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        wanted = nil
        served = nil
        closeListener()
        onState(.failed("Browser cameras are unavailable: \(error.localizedDescription)"))
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            if let self, listener == nil { refresh() }
        }
    }

    private var publicCertificate: URL { folder.appending(path: "FormGrid.cer") }

    private func report(_ hosts: [String]) {
        guard let port = listener?.port, port != .any, let authority else { return }
        // The first address is the one other devices most likely reach, but the certificate covers only local ones.
        guard let url = URL(string: "https://\(hosts.first(where: LocalScope.contains) ?? hosts.first ?? "localhost"):\(port.rawValue)/") else { return }
        let invitation = URL(string: "#\(code.formatted)", relativeTo: url)?.absoluteURL ?? url
        onState(.running(Address(page: url, invitation: invitation, certificate: publicCertificate, fingerprint: authority.fingerprint)))
    }

    private func accept(_ connection: NWConnection) {
        guard isRunning, let authority, connections.count < Self.maxConnections else { return connection.cancel() }
        let web = WebConnection(connection, page: page, pageVersion: pageVersion, certificate: authority.certificate, code: code, hub: hub)
        let id = ObjectIdentifier(web)
        connections[id] = web
        web.start { [weak self] in self?.queue.async { [weak self] in self?.connections[id] = nil } }
    }
}

/// One browser connection: answers a page request, or becomes a WebSocket. Everything runs on its own `queue`, so one
/// camera does not hold up another.
private final class WebConnection: @unchecked Sendable {
    /// Before the code is proved only a short greeting is accepted, afterwards whole frames.
    private static let maxGreetingLength = 1024
    private static let maxMessageLength = 4 * 1024 * 1024

    private struct Greeting: Decodable {
        var proof: String
        var hello: Hello
    }

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "formgrid.web-connection", qos: .userInitiated)
    private let page: Data
    private let pageVersion: String
    private let certificate: Data
    private let code: PairingCode
    private let hub: HubServer
    /// Sent to the browser, which answers with a proof made from it and the code.
    private let challenge = UUID().uuidString
    private var isRefused = false
    private var camera: HubServer.Browser?
    private var onClose: (() -> Void)?
    private var head = Data()
    private var socket: WebSocketParser?
    private var lastHeard = DispatchTime.now()

    init(_ connection: NWConnection, page: Data, pageVersion: String, certificate: Data, code: PairingCode, hub: HubServer) {
        self.connection = connection
        self.page = page
        self.pageVersion = pageVersion
        self.certificate = certificate
        self.code = code
        self.hub = hub
    }

    /// `onClose` runs on the connection's queue.
    func start(onClose: @escaping @Sendable () -> Void) { queue.async { self.open(onClose) } }

    func cancel() { queue.async { self.close() } }

    private func open(_ onClose: @escaping @Sendable () -> Void) {
        self.onClose = onClose
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.receive()
            case .waiting, .failed: self?.close()
            default: break
            }
        }
        connection.start(queue: queue)
        watch()
    }

    private func close() {
        guard let onClose else { return }
        self.onClose = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        camera?.closed()
        camera = nil
        onClose()
    }

    /// Silent connections must not take up places. The page speaks every second.
    private func watch() {
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, onClose != nil else { return }
            if lastHeard + 10 < .now() { close() } else { watch() }
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, onClose != nil else { return }
            if let data, !data.isEmpty {
                lastHeard = .now()
                do { try handle(data) } catch { return close() }
            }
            if isComplete || error != nil { return close() }
            if onClose != nil { receive() }
        }
    }

    private func handle(_ data: Data) throws {
        if socket != nil {
            socket?.append(data)
            return try readMessages()
        }
        head.append(data)
        guard let request = try HTTPRequestHead(head) else { return }
        head = Data()
        if request.path == "/socket" {
            guard let key = request.webSocketKey else { return respond("403 Forbidden", Data("Forbidden".utf8)) }
            let digest = Insecure.SHA1.hash(data: Data("\(key)258EAFA5-E914-47DA-95CA-C5AB0DC85B11".utf8))
            send(Data("""
            HTTP/1.1 101 Switching Protocols\r
            Upgrade: websocket\r
            Connection: Upgrade\r
            Sec-WebSocket-Accept: \(Data(digest).base64EncodedString())\r
            \r

            """.utf8))
            socket = WebSocketParser(maxLength: Self.maxGreetingLength)
            send(WebSocketMessage.text(#"{"challenge":"\#(challenge)","page":"\#(pageVersion)"}"#).encoded())
        } else if request.method != "GET" {
            respond("405 Method Not Allowed", Data("Method not allowed".utf8))
        } else if request.path == "/", let host = request.host {
            respond("200 OK", page, type: "text/html; charset=utf-8", host: host)
        } else if request.path == "/FormGrid.cer" {
            // With this type iOS and Android offer to install the file.
            respond("200 OK", certificate, type: "application/x-x509-ca-cert")
        } else {
            respond("404 Not Found", Data("Not found".utf8))
        }
    }

    private func readMessages() throws {
        while let message = try socket?.next() {
            switch message {
            case .text(let text): try greet(text)
            case .binary(let data):
                guard let camera else { throw WebProtocolError.malformed }
                camera.receive(try WireMessage(whole: data))
            case .ping(let payload): send(WebSocketMessage.pong(answering: payload))
            case .close: return send(WebSocketMessage.close.encoded(), thenClose: true)
            case .pong: break
            }
        }
    }

    private func greet(_ text: String) throws {
        guard camera == nil, !isRefused else { throw WebProtocolError.malformed }
        let greeting = try JSONDecoder().decode(Greeting.self, from: Data(text.utf8))
        guard code.verifies(greeting.proof, of: challenge) else {
            isRefused = true
            // The pause slows guessing down.
            return queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.send(WebSocketMessage.text(#"{"error":"code"}"#).encoded(), thenClose: true)
            }
        }
        socket?.maxLength = Self.maxMessageLength
        var hello = greeting.hello
        // A browser must not take the place of an iPhone with the app.
        hello.deviceID = "web-" + hello.deviceID.prefix(64)
        hello.name = String(hello.name.prefix(64))
        camera = hub.join(BrowserLink(self), hello: hello)
    }

    /// The hub's way to this browser. The hub works on its own queue.
    private final class BrowserLink: MessageLink {
        private weak let connection: WebConnection?
        private let queue: DispatchQueue

        init(_ connection: WebConnection) {
            self.connection = connection
            queue = connection.queue
        }

        func send(_ message: WireMessage) {
            guard let data = try? message.encoded() else { return }
            queue.async { [connection] in connection?.send(WebSocketMessage.binary(data).encoded()) }
        }

        func close() { queue.async { [connection] in connection?.close() } }

        func closeAfterSending() {
            queue.asyncAfter(deadline: .now() + 0.5) { [weak connection] in connection?.close() }
        }
    }

    private func respond(_ status: String, _ body: Data, type: String = "text/plain; charset=utf-8", host: String? = nil) {
        // Some versions of Safari do not count the socket as 'self'.
        let sources = host.map {
            "; script-src 'unsafe-inline'; style-src 'unsafe-inline'; worker-src blob:; connect-src 'self' wss://\($0)"
        } ?? ""
        send(Data("""
        HTTP/1.1 \(status)\r
        Content-Type: \(type)\r
        Content-Length: \(body.count)\r
        Content-Security-Policy: default-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'\(sources)\r
        Cache-Control: no-store\r
        X-Content-Type-Options: nosniff\r
        Referrer-Policy: no-referrer\r
        Connection: close\r
        \r

        """.utf8) + body, thenClose: true)
    }

    private func send(_ data: Data, thenClose: Bool = false) {
        connection.send(content: data, contentContext: thenClose ? .finalMessage : .defaultMessage,
                        completion: .contentProcessed { [weak self] error in
            if thenClose || error != nil { self?.close() }
        })
    }
}

/// Names and addresses by which this Mac is reached on the local network.
enum LocalHosts {
    static func current() -> [String] {
        let name = (SCDynamicStoreCopyLocalHostName(nil) as String?).map { "\($0).local" }
        return addresses() + [name].compactMap { $0 }
    }

    /// IPv4 addresses of Wi-Fi and Ethernet, `en0` first. VPN and virtual interfaces have other names.
    private static func addresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var found: [(name: String, address: String)] = []
        for item in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let interface = item?.pointee, let address = interface.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET), interface.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let name = String(cString: interface.ifa_name)
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard name.hasPrefix("en"), getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count),
                                                    nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let host = String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            // Self-assigned: there is no network behind it.
            if !host.hasPrefix("169.254.") { found.append((name, host)) }
        }
        return found.sorted { ($0.name.count, $0.name) < ($1.name.count, $1.name) }.map(\.address)
    }
}
#endif
