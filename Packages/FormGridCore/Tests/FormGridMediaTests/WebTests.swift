#if os(macOS)
import CryptoKit
import FormGridCore
import Foundation
import os
import Security
import Testing
@testable import FormGridMedia

/// Trusts exactly one certificate, checked for the host as a browser would do after the user installed it.
private final class Pinned: NSObject, URLSessionDelegate, @unchecked Sendable {
    let certificate: Data
    init(_ certificate: Data) { self.certificate = certificate }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard let trust = challenge.protectionSpace.serverTrust,
              let anchor = SecCertificateCreateWithData(nil, certificate as CFData) else { return (.cancelAuthenticationChallenge, nil) }
        SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        return SecTrustEvaluateWithError(trust, nil) ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
    }
}

private func temporaryFolder() -> URL { FileManager.default.temporaryDirectory.appending(path: "web-\(UUID().uuidString)") }

/// What a phone decides that has installed `root`.
private func accepts(_ certificate: Data, root: Data, host: String) -> Bool {
    let chain = [certificate, root].compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
    var trust: SecTrust?
    SecTrustCreateWithCertificates(chain as CFArray, SecPolicyCreateSSL(true, host as CFString), &trust)
    guard chain.count == 2, let trust else { return false }
    SecTrustSetAnchorCertificates(trust, [chain[1]] as CFArray)
    SecTrustSetAnchorCertificatesOnly(trust, true)
    return SecTrustEvaluateWithError(trust, nil)
}

@Test func certificateRotatesUnderOneRoot() throws {
    let folder = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "certificate.json"), rootFile = folder.appending(path: "authority.json")
    let day: TimeInterval = 86_400, now = Date()
    let root = try WebAuthority.load(from: rootFile, now: now)
    func load(_ hosts: [String], after days: Double = 0) throws -> WebCertificate {
        try WebCertificate.load(from: file, authority: WebAuthority.load(from: rootFile, now: now + days * day),
                                hosts: hosts, now: now + days * day)
    }
    let first = try load(["10.0.0.1", "mac.local", "8.8.8.8", "example.com", "a\nb.local"])
    // Addresses outside the limits of the root are left out instead of spoiling the rest.
    #expect(first.hosts == ["localhost", "127.0.0.1", "::1", "10.0.0.1", "mac.local"])
    for host in first.hosts { #expect(accepts(first.certificate, root: root.certificate, host: host), "\(host)") }
    #expect(!accepts(first.certificate, root: root.certificate, host: "10.0.0.2"))
    for file in [file, rootFile] {
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
    }
    // Stays the same while it is good.
    #expect(try load(["10.0.0.1"], after: 300).certificate == first.certificate)
    // A new network adds its address and keeps the old one. Phones go on trusting the page.
    let second = try load(["10.0.0.2"])
    #expect(second.certificate != first.certificate && second.keyPEM != first.keyPEM)
    #expect(accepts(second.certificate, root: root.certificate, host: "10.0.0.1"))
    #expect(accepts(second.certificate, root: root.certificate, host: "10.0.0.2"))
    #expect(try load(["10.0.0.1"]).certificate == second.certificate)
    // Close to the end it is replaced ahead of time, still under the same root.
    #expect(try load(["10.0.0.1"], after: 340).certificate != second.certificate)
    #expect(try WebAuthority.load(from: rootFile, now: now + 3000 * day).certificate == root.certificate)
    // A damaged file is not fatal. A new root brings a new certificate.
    try Data("{".utf8).write(to: file)
    #expect(try load([]).identity != nil)
    try Data("{".utf8).write(to: rootFile)
    let renewed = try load([])
    #expect(!accepts(renewed.certificate, root: root.certificate, host: "localhost"))
    #expect(try accepts(renewed.certificate, root: WebAuthority.load(from: rootFile, now: now).certificate, host: "localhost"))
}

@Test func servesPageAndSocketAndChangesCertificateOnTheFly() async throws {
    let folder = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "web-certificate.json")
    final class Shared: @unchecked Sendable {
        private let lock = NSLock()
        private var _state = WebServer.State.stopped, _hosts = ["localhost"]
        var state: WebServer.State { get { lock.withLock { _state } } set { lock.withLock { _state = newValue } } }
        var hosts: [String] { get { lock.withLock { _hosts } } set { lock.withLock { _hosts = newValue } } }
    }
    func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(condition())
    }
    let shared = Shared()
    let port = UInt16.random(in: 20_000...40_000)
    let code = PairingCode("ABCD2345")!
    let hub = HubServer(name: "test", code: code)
    defer { hub.stop() }
    let server = WebServer(page: Data("<p>page</p>".utf8), folder: folder, code: code, hub: hub, port: port,
                           findHosts: { shared.hosts }, onState: { shared.state = $0 })
    server.start()
    defer { server.stop() }
    let base = "localhost:\(port)"
    try await wait { if case .running = shared.state { true } else { false } }
    guard case .running(let address) = shared.state else { return }
    #expect(address.page.absoluteString == "https://\(base)/")
    #expect(address.invitation.absoluteString == "https://\(base)/#ABCD-2345")

    // Like a phone that installed the root certificate once.
    let root = try Data(contentsOf: address.certificate)
    let old = try Data(contentsOf: file)
    let session = URLSession(configuration: .ephemeral, delegate: Pinned(root), delegateQueue: nil)
    let (body, response) = try await session.data(from: URL(string: "https://\(base)/")!)
    #expect(String(decoding: body, as: UTF8.self) == "<p>page</p>")
    let http = try #require(response as? HTTPURLResponse)
    #expect(http.statusCode == 200)
    #expect(http.value(forHTTPHeaderField: "Content-Security-Policy")?.contains("wss://\(base)") == true)
    let (download, kind) = try await session.data(from: URL(string: "https://\(base)/FormGrid.cer")!)
    #expect(download == root)
    #expect((kind as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") == "application/x-x509-ca-cert")
    let (_, missing) = try await session.data(from: URL(string: "https://\(base)/etc/passwd")!)
    #expect((missing as? HTTPURLResponse)?.statusCode == 404)

    var request = URLRequest(url: URL(string: "wss://\(base)/socket")!)
    request.setValue("https://example.com", forHTTPHeaderField: "Origin")
    let foreign = session.webSocketTask(with: request)
    foreign.resume()
    await #expect(throws: (any Error).self) { try await foreign.receive() }

    request.setValue("https://\(base)", forHTTPHeaderField: "Origin")
    let socket = session.webSocketTask(with: request)
    socket.resume()
    try await greet(socket, code: code, id: "a")
    try await wait { hub.channels[0].snapshot().isOnline }

    // A new address replaces the certificate; the open socket goes on and the phone accepts the new certificate too.
    shared.hosts = ["localhost", "10.9.8.7"]
    server.check()
    try await wait { (try? Data(contentsOf: file)).map { String(decoding: $0, as: UTF8.self).contains("10.9.8.7") } ?? false }
    #expect(try Data(contentsOf: file) != old)
    let later = URLSession(configuration: .ephemeral, delegate: Pinned(root), delegateQueue: nil)
    var status: Int?
    for _ in 0..<50 where status == nil {
        status = (try? await later.data(from: URL(string: "https://\(base)/")!).1 as? HTTPURLResponse)?.statusCode
        if status == nil { try await Task.sleep(for: .milliseconds(100)) }
    }
    #expect(status == 200)
    try await socket.send(.data(WireMessage.status(CameraStatus(captureFPS: 42)).encoded()))
    try await wait { hub.channels[0].snapshot().status.captureFPS == 42 }
    socket.cancel()
    try await wait { !hub.channels[0].snapshot().isOnline }
}

/// Switching off and on quickly, and changes during a check, must end with one working server.
@Test func serverSurvivesQuickSwitching() async throws {
    let folder = temporaryFolder(), port = UInt16.random(in: 40_001...60_000)
    defer { try? FileManager.default.removeItem(at: folder) }
    let states = OSAllocatedUnfairLock(initialState: [WebServer.State]())
    let hub = HubServer(name: "test", code: PairingCode("ABCD2345")!)
    let server = WebServer(page: Data("page".utf8), folder: folder, code: PairingCode("ABCD2345")!, hub: hub, port: port,
                           // A public address is not covered by the certificate.
                           findHosts: { ["203.0.113.5", "localhost"] }) { state in states.withLock { $0.append(state) } }
    defer { server.stop() }
    func waitUntilRunning() async throws -> WebServer.Address? {
        for _ in 0..<250 {
            if case .running(let address) = states.withLock({ $0.last }) { return address }
            try await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }
    server.start()
    _ = try #require(try await waitUntilRunning())
    for round in 0..<20 {
        server.stop()
        server.start()
        server.check()
        if round % 5 == 0 { try await Task.sleep(for: .milliseconds(30)) }
    }
    // The last "stopped" is reported in order, so a "running" after it belongs to the last start.
    server.stop()
    server.start()
    for _ in 0..<250 where states.withLock({ $0.filter { $0 == .stopped }.count }) < 21 { try await Task.sleep(for: .milliseconds(20)) }
    let address = try #require(try await waitUntilRunning())
    let session = URLSession(configuration: .ephemeral, delegate: Pinned(try Data(contentsOf: address.certificate)), delegateQueue: nil)
    let (data, _) = try await session.data(from: address.page)
    #expect(String(decoding: data, as: UTF8.self) == "page")
    #expect(!states.withLock { $0.contains { if case .failed = $0 { true } else { false } } })
}

/// Answers the challenge like the page does.
private func greet(_ socket: URLSessionWebSocketTask, code: PairingCode, id: String) async throws {
    struct Challenge: Decodable { var challenge: String }
    guard case .string(let text) = try await socket.receive() else { throw MediaError("No challenge") }
    let challenge = try JSONDecoder().decode(Challenge.self, from: Data(text.utf8)).challenge
    let proof = HMAC<SHA256>.authenticationCode(for: Data(challenge.utf8), using: SymmetricKey(data: Data(code.value.utf8)))
        .map { String(format: "%02x", $0) }.joined()
    try await socket.send(.string(#"{"proof":"\#(proof)","hello":{"version":1,"deviceID":"\#(id)","name":"Android · Chrome"}}"#))
}

@Suite(.serialized) struct BrowserTests {
    private final class Setup {
        let folder = temporaryFolder(), code = PairingCode("ABCD2345")!
        let presses = OSAllocatedUnfairLock(initialState: 0)
        let hub: HubServer, server: WebServer, session: URLSession, request: URLRequest

        init() async throws {
            final class Box: @unchecked Sendable { let lock = NSLock(); var address: WebServer.Address? }
            let box = Box(), port = UInt16.random(in: 40_001...60_000)
            let presses = presses
            hub = HubServer(name: "test", code: code, onTrigger: { presses.withLock { $0 += 1 } })
            server = WebServer(page: Data(), folder: folder, code: code, hub: hub, port: port, findHosts: { ["localhost"] }) { state in
                if case .running(let address) = state { box.lock.withLock { box.address = address } }
            }
            server.start()
            for _ in 0..<500 where box.lock.withLock({ box.address }) == nil { try await Task.sleep(for: .milliseconds(20)) }
            let root = try Data(contentsOf: #require(box.lock.withLock { box.address }).certificate)
            session = URLSession(configuration: .ephemeral, delegate: Pinned(root), delegateQueue: nil)
            var request = URLRequest(url: URL(string: "wss://localhost:\(port)/socket")!)
            request.setValue("https://localhost:\(port)", forHTTPHeaderField: "Origin")
            self.request = request
        }

        func open() -> URLSessionWebSocketTask {
            let socket = session.webSocketTask(with: request)
            socket.resume()
            return socket
        }

        deinit {
            server.stop()
            hub.stop()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(condition())
    }

    @Test func nothingIsAcceptedWithoutTheCode() async throws {
        let setup = try await Setup()
        let wrong = setup.open()
        try await greet(wrong, code: PairingCode("ZZZZ2345")!, id: "x")
        guard case .string(let answer) = try await wrong.receive() else { Issue.record("no answer"); return }
        #expect(answer.contains("error"))
        await #expect(throws: (any Error).self) { try await wrong.receive() }

        // Frames before the greeting end the connection.
        let hasty = setup.open()
        _ = try await hasty.receive()
        try await hasty.send(.data(WireMessage.trigger.encoded()))
        await #expect(throws: (any Error).self) { try await hasty.receive() }
        #expect(!setup.hub.channels.contains { $0.snapshot().isOnline })
        withExtendedLifetime(setup) {}
    }

    /// The page reads exactly this JSON.
    @Test func settingsReachEveryBrowserAlsoLater() async throws {
        let setup = try await Setup()
        func commands(_ socket: URLSessionWebSocketTask, _ count: Int) async throws -> [String] {
            var found: [String] = []
            while found.count < count, case .data(let data) = try await socket.receive() {
                guard data[data.startIndex + 4] == 7 else { continue }
                // The fields of a stream come in any order.
                let json = try JSONSerialization.jsonObject(with: data.dropFirst(5)) as? [String: [String: Any]]
                if let stream = json?["setStream"]?["_0"] as? [String: Any] {
                    found.append((["setStream"] + ["height", "fps", "bitrate", "picture"].map { "\(stream[$0] ?? "-")" }).joined(separator: " "))
                } else {
                    found.append(String(decoding: data.dropFirst(5), as: UTF8.self))
                }
            }
            return found
        }
        func stream(_ picture: String) -> String { "setStream 1080 60 6000000 \(picture)" }
        let first = setup.open()
        try await greet(first, code: setup.code, id: "a")
        #expect(try await commands(first, 2) == [#"{"setLocked":{"_0":false}}"#, stream("smooth")])
        setup.hub.apply(CameraSettings(isLocked: true, picture: .sharp))
        let wanted = [#"{"setLocked":{"_0":true}}"#, stream("sharp")]
        #expect(try await commands(first, 2) == wanted)
        let second = setup.open()
        try await greet(second, code: setup.code, id: "b")
        #expect(try await commands(second, 2) == wanted)
        setup.hub.reloadBrowsers()
        #expect(try await commands(second, 1) == [#"{"reload":{}}"#])

        let long = String(repeating: "x", count: 5_000)
        try await second.send(.data(WireMessage.status(CameraStatus(diagnostics: ["agent": long, long: "y"])).encoded()))
        try await wait { setup.hub.channels[1].snapshot().status.diagnostics == ["agent": String(long.prefix(200))] }

        // A browser that was away gets the new picture too.
        #expect(try await commands(first, 1) == [#"{"reload":{}}"#])
        second.cancel()
        try await wait { !setup.hub.channels[1].snapshot().isOnline }
        setup.hub.apply(CameraSettings(isLocked: true, picture: .smooth))
        #expect(try await commands(first, 2) == [wanted[0], stream("smooth")])
        let again = setup.open()
        try await greet(again, code: setup.code, id: "b")
        #expect(try await commands(again, 2) == [wanted[0], stream("smooth")])
        // During a take only the lock changes. The picture follows when the last take ends.
        let takes = [setup.hub.beginTake(from: 0), setup.hub.beginTake(from: 0)]
        setup.hub.apply(CameraSettings(isLocked: false, picture: .sharp))
        #expect(try await commands(first, 2) == [#"{"setLocked":{"_0":false}}"#, stream("smooth")])
        setup.hub.endTake(takes[0])
        setup.hub.apply(CameraSettings(isLocked: true, picture: .sharp))
        #expect(try await commands(first, 2) == [wanted[0], stream("smooth")])
        setup.hub.endTake(takes[1])
        #expect(try await commands(first, 2) == wanted)
        first.cancel()
        again.cancel()
    }

    /// Only a camera that says what it can do gets the zoom, and it gets it again after coming back.
    @Test func zoomBelongsToThePhone() async throws {
        let setup = try await Setup(), hub = setup.hub
        func nextZoom(_ socket: URLSessionWebSocketTask) async throws -> Double {
            while true {
                guard case .data(let data) = try await socket.receive() else { continue }
                if case .command(.setZoom(let factor)) = try WireMessage(whole: data) { return factor }
            }
        }
        func report(_ socket: URLSessionWebSocketTask) async throws {
            try await socket.send(.data(WireMessage.status(CameraStatus(zoom: CameraZoom(factor: 1, min: 1, max: 5))).encoded()))
        }
        let first = setup.open()
        try await greet(first, code: setup.code, id: "a")
        try await wait { hub.channels[0].snapshot().isOnline }
        hub.setZoom(2, camID: "cam_1")
        hub.setZoom(3, camID: "cam_1")
        try await report(first)
        // Neither 2 nor 3 was sent before the report.
        #expect(try await nextZoom(first) == 3)
        hub.setZoom(1.5, camID: "cam_1")
        #expect(try await nextZoom(first) == 1.5)
        first.cancel()
        try await wait { !hub.channels[0].snapshot().isOnline }
        let again = setup.open(), other = setup.open()
        try await greet(again, code: setup.code, id: "a")
        try await report(again)
        #expect(try await nextZoom(again) == 1.5)
        try await greet(other, code: setup.code, id: "b")
        try await report(other)
        #expect(try await nextZoom(other) == 1)
        again.cancel()
        other.cancel()
    }

    @Test func browserVideoBecomesATake() async throws {
        let setup = try await Setup(), hub = setup.hub
        let socket = setup.open()
        try await greet(socket, code: setup.code, id: "phone")
        // This clock runs 100 s ahead of the Mac, as a browser's own clock would differ.
        let ahead: Int64 = 100_000_000_000
        let reader = Task {
            while !Task.isCancelled, case .data(let data) = try await socket.receive() {
                if case .ping(let sent) = try WireMessage(whole: data) {
                    let now = HostClock.nowNs + ahead
                    try await socket.send(.data(WireMessage.pong(hubSentNs: sent, cameraReceivedNs: now, cameraSentNs: now).encoded()))
                }
            }
        }
        let (stream, feed) = AsyncStream.makeStream(of: [WireMessage].self)
        nonisolated(unsafe) var last: VideoFormat?
        nonisolated(unsafe) let encoder = try VideoEncoder(width: 640, height: 360, fps: 60) { format, frame in
            feed.yield((format == last ? [] : [.format(format)]) + [.frame(frame)])
            last = format
        }
        nonisolated(unsafe) var index: UInt64 = 0
        let camera = SyntheticCamera(width: 640, height: 360, fps: 60) { buffer, time in
            index += 1
            encoder.encode(buffer, index: index, ptsNs: time + ahead)
        }
        let writer = Task { for await messages in stream { for message in messages { try await socket.send(.data(message.encoded())) } } }
        defer { camera.stop(); feed.finish(); reader.cancel(); writer.cancel(); socket.cancel() }

        try await wait { hub.channels[0].snapshot().bufferMs > 1500 }
        let info = hub.channels[0].snapshot()
        #expect(info.deviceName == "Android · Chrome")
        #expect(try abs(#require(info.clockOffsetNs) - ahead) < 5_000_000)
        #expect(info.dropped == 0)
        try await socket.send(.data(WireMessage.trigger.encoded()))
        try await wait { setup.presses.withLock { $0 } == 1 }
        let shot = try await ShotWriter(root: setup.folder.appending(path: "shots"), preSeconds: 1, postSeconds: 1)
            .save(channels: hub.channels, triggerNs: HostClock.nowNs)
        let track = try #require(try shot.tracks(manifest: shot.manifest()).first)
        #expect(track.timesNs.first! <= -1_000_000_000 && track.timesNs.last! > 900_000_000)

        // The same browser in another tab takes over, and the first tab is told to give up.
        let second = setup.open()
        try await greet(second, code: setup.code, id: "phone")
        try await wait { socket.closeCode != .invalid || socket.state == .completed || hub.channels[0].snapshot().status.captureFPS == 0 }
        try await second.send(.data(WireMessage.status(CameraStatus(captureFPS: 7)).encoded()))
        try await wait { hub.channels[0].snapshot().status.captureFPS == 7 }
        #expect(hub.channels[0].snapshot().isOnline)
        #expect(!hub.channels[1].snapshot().isOnline)
        second.cancel()
    }
}
#endif
