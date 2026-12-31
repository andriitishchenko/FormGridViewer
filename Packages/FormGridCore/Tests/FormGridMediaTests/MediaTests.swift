import AVFoundation
import CoreImage
import FormGridCore
import Network
import Testing
@testable import FormGridMedia

/// A phone without a camera: synthetic picture, real encoder, real TLS connection.
private final class FakePhone: @unchecked Sendable {
    let link: CameraLink
    private let camera: SyntheticCamera
    private let states = NSLock()
    private var _state: CameraLink.State = .idle
    var state: CameraLink.State { states.withLock { _state } }

    init(id: String, width: Int = 640, height: Int = 360) throws {
        final class Box: @unchecked Sendable { weak var phone: FakePhone?; var index: UInt64 = 0 }
        let box = Box()
        let link = CameraLink(deviceID: id, name: "Phone \(id)") { state in
            box.phone?.states.withLock { box.phone?._state = state }
        } onCommand: { _ in }
        nonisolated(unsafe) let encoder = try VideoEncoder(width: width, height: height, fps: 60) { format, frame in
            link.send(frame, format: format)
        }
        self.link = link
        camera = SyntheticCamera(width: width, height: height, fps: 60) { buffer, pts in
            box.index += 1
            encoder.encode(buffer, index: box.index, ptsNs: pts)
        }
        box.phone = self
    }

    func connect(_ hub: HubServer, code: PairingCode) {
        link.start(code: code, endpoint: .hostPort(host: "127.0.0.1", port: hub.port!))
    }

    /// Finds a running Mac app on the network, as a real phone does.
    func search(code: PairingCode) { link.start(code: code) }

    func stop() { camera.stop(); link.stop() }
}

private func waitUntil(_ seconds: Double = 10, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

private func startHub(code: PairingCode, owners: [String?] = []) async throws -> HubServer {
    let hub = HubServer(name: "test", code: code, owners: owners)
    try hub.start(advertise: false)
    #expect(await waitUntil { (hub.port?.rawValue ?? 0) != 0 })
    return hub
}

private func decodedFrameTimes(_ url: URL) async throws -> [CMTime] {
    let asset = AVURLAsset(url: url)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
    reader.add(output)
    #expect(reader.startReading())
    var times: [CMTime] = []
    while let sample = output.copyNextSampleBuffer() {
        if sample.imageBuffer != nil { times.append(sample.presentationTimeStamp) }
    }
    #expect(reader.status == .completed)
    return times
}

/// How much greener than red a row is, at its right edge.
private func greenness(_ image: CGImage, y: Int) -> Int {
    var pixel = [UInt8](repeating: 0, count: 4)
    let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let point = image.cropping(to: CGRect(x: image.width - 4, y: y, width: 1, height: 1))!
    context.draw(point, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    return Int(pixel[1]) - Int(pixel[0])
}

@Suite(.serialized) struct StandTests {
    @Test func shotIsPlayableAndMatchesItsLog() async throws {
        let code = PairingCode.random()
        let hub = try await startHub(code: code)
        let phones = try ["a", "b", "c", "d", "e"].map { try FakePhone(id: $0) }
        for phone in phones { phone.connect(hub, code: code) }
        defer { phones.forEach { $0.stop() }; hub.stop() }
        #expect(await waitUntil { hub.channels.allSatisfy { $0.snapshot().bufferMs > 2500 } })
        for channel in hub.channels {
            let info = channel.snapshot()
            // Both ends run on this Mac, so the real offset is zero.
            #expect(abs(info.clockOffsetNs ?? .max) < 5_000_000)
            #expect(info.fps > 50)
        }

        let root = FileManager.default.temporaryDirectory.appending(path: "shots-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = ShotWriter(root: root, preSeconds: 1, postSeconds: 1)
        let trigger = HostClock.nowNs
        // Two presses at once must give two shots, not one that replaces the other.
        async let one = writer.save(channels: hub.channels, triggerNs: trigger)
        async let two = writer.save(channels: hub.channels, triggerNs: trigger)
        let saved = try await [one, two]
        #expect(try ShotFolder.list(in: root).count == 2)

        let shot = saved[0]
        let manifest = try shot.manifest()
        #expect(manifest.cameras.map(\.camID) == ["cam_1", "cam_2", "cam_3", "cam_4", "cam_5"])
        let tracks = try shot.tracks(manifest: manifest)
        for (camera, track) in zip(manifest.cameras, tracks) {
            #expect(track.timesNs.first! <= -1_000_000_000)
            #expect(track.timesNs.last! > 950_000_000)
            let times = try await decodedFrameTimes(shot.url.appending(path: camera.file))
            #expect(times.count == track.timesNs.count)
            for (decoded, logged) in zip(times, track.timesNs) {
                #expect(abs(decoded.ns - (logged - track.timesNs[0])) < 2_000)
            }
        }

        // Exports carry the overlay, keep the size and leave the original alone.
        let movie = shot.url.appending(path: "cam_1.mov")
        let original = try Data(contentsOf: movie)
        let overlay = CameraOverlay(items: [OverlayItem(kind: .horizontal, points: [PixelPoint(x: 9, y: 40)])])
        let still = root.appending(path: "still.png"), video = root.appending(path: "video.mov")
        try await ShotExporter.exportStill(movie: movie, atNs: tracks[0].fileTimeNs(ofFrame: 30), overlay: overlay, to: still)
        try await ShotExporter.exportVideo(movie: movie, overlay: overlay, to: video)
        #expect(try Data(contentsOf: movie) == original)
        #expect(try await decodedFrameTimes(video).count >= tracks[0].timesNs.count - 1)
        let source = try #require(CGImageSourceCreateWithURL(still as CFURL, nil))
        for image in [try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)),
                      try await ShotExporter.frame(of: video, atNs: 500_000_000)] {
            #expect(image.width == 640 && image.height == 360)
            // The mirrored row must stay plain background, so a flipped overlay is caught too.
            #expect(greenness(image, y: 40) - greenness(image, y: 320) > 40)
        }
    }

    @Test func brokenCameraDoesNotCostTheOthersTheirTake() async throws {
        let code = PairingCode.random()
        let hub = try await startHub(code: code)
        let phone = try FakePhone(id: "good")
        phone.connect(hub, code: code)
        let broken = CameraLink(deviceID: "broken", name: "Broken") { _ in } onCommand: { _ in }
        broken.start(code: code, endpoint: .hostPort(host: "127.0.0.1", port: hub.port!))
        let format = VideoFormat(codec: .hevc, width: 640, height: 360, parameterSets: [Data([1])])
        let feed = Task {
            for index in UInt64(0)... {
                broken.send(WireFrame(index: index, ptsNs: HostClock.nowNs, isKeyframe: true, data: Data([0])), format: format)
                try await Task.sleep(for: .milliseconds(16))
            }
        }
        defer { feed.cancel(); broken.stop(); phone.stop(); hub.stop() }
        #expect(await waitUntil { hub.channels[0].snapshot().bufferMs > 1000 && hub.channels[1].snapshot().bufferMs > 1000 })
        let root = FileManager.default.temporaryDirectory.appending(path: "shots-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let shot = try await ShotWriter(root: root, preSeconds: 0.5, postSeconds: 0).save(
            channels: hub.channels, triggerNs: HostClock.nowNs, names: ["cam_1": "One", "cam_2": "Two"])
        #expect(try shot.manifest().cameras.map(\.deviceName) == ["Phone good"])
        #expect(try shot.manifest().cameras.allSatisfy { $0.name == ($0.camID == "cam_1" ? "One" : "Two") })
        #expect(try FileManager.default.contentsOfDirectory(atPath: shot.url.path).filter { $0.hasSuffix(".mov") }.count == 1)
    }

    @Test func wrongCodeIsRefused() async throws {
        let hub = try await startHub(code: .random())
        let phone = try FakePhone(id: "x")
        phone.connect(hub, code: .random())
        defer { phone.stop(); hub.stop() }
        try await Task.sleep(for: .seconds(2))
        #expect(!hub.channels.contains { $0.snapshot().isOnline })
        if case .connected = phone.state { Issue.record("connected with a wrong code") }
    }

    @Test func droppedCameraReturnsToItsPlaceWithoutStoppingOthers() async throws {
        let code = PairingCode.random()
        let hub = try await startHub(code: code, owners: ["b", "a"])
        let a = try FakePhone(id: "a")
        let b = try FakePhone(id: "b")
        a.connect(hub, code: code)
        b.connect(hub, code: code)
        defer { a.stop(); b.stop(); hub.stop() }
        #expect(await waitUntil { hub.channels[0].snapshot().bufferMs > 500 && hub.channels[1].snapshot().bufferMs > 500 })
        #expect(hub.channels[1].snapshot().deviceName == "Phone a")
        a.link.stop()
        #expect(await waitUntil { !hub.channels[1].snapshot().isOnline })
        let kept = hub.channels[1].snapshot().bufferMs
        try await Task.sleep(for: .seconds(1))
        #expect(hub.channels[0].snapshot().fps > 50)
        #expect(hub.channels[1].snapshot().bufferMs == kept)
        a.connect(hub, code: code)
        #expect(await waitUntil { hub.channels[1].snapshot().bufferMs > kept + 1000 })
        #expect(hub.channels[1].snapshot().dropped == 0)
    }

    @Test func forgottenCameraFreesItsPlace() async throws {
        let code = PairingCode.random()
        let hub = try await startHub(code: code)
        let a = try FakePhone(id: "a")
        a.connect(hub, code: code)
        defer { a.stop(); hub.stop() }
        #expect(await waitUntil { hub.channels[0].snapshot().bufferMs > 300 })
        // Not while it is connected.
        hub.forget(camID: "cam_1")
        _ = hub.port
        #expect(hub.channels[0].snapshot().isOnline)
        a.link.stop()
        #expect(await waitUntil { !hub.channels[0].snapshot().isOnline })
        // Not while its video may belong to a take.
        let take = hub.beginTake(from: HostClock.nowNs)
        hub.forget(camID: "cam_1")
        _ = hub.port
        #expect(hub.channels[0].snapshot().deviceName == "Phone a")
        hub.endTake(take)
        hub.forget(camID: "cam_1")
        _ = hub.port
        #expect(hub.channels[0].snapshot().deviceName == nil && hub.channels[0].snapshot().bufferMs == 0)
        let b = try FakePhone(id: "b")
        b.connect(hub, code: code)
        defer { b.stop() }
        #expect(await waitUntil { hub.channels[0].snapshot().deviceName == "Phone b" && hub.channels[0].snapshot().bufferMs > 300 })
    }

    @Test func newPhoneDoesNotInheritVideo() async throws {
        let code = PairingCode.random()
        // Every place belongs to a phone; only two of them are here.
        let hub = try await startHub(code: code, owners: ["a", "b", "x", "y", "z"])
        let a = try FakePhone(id: "a"), b = try FakePhone(id: "b"), new = try FakePhone(id: "new")
        defer { [a, b, new].forEach { $0.stop() }; hub.stop() }
        a.connect(hub, code: code)
        b.connect(hub, code: code)
        #expect(await waitUntil { hub.channels[0].snapshot().bufferMs > 1500 && hub.channels[1].snapshot().bufferMs > 500 })
        // The video of a phone that has left stays until the take is over, so the new one gets the next place.
        let take = hub.beginTake(from: 0)
        a.link.stop()
        #expect(await waitUntil { !hub.channels[0].snapshot().isOnline })
        new.connect(hub, code: code)
        #expect(await waitUntil { hub.channels[2].snapshot().deviceName == "Phone new" })
        #expect(hub.channels[0].snapshot().bufferMs > 1500)
        new.link.stop()
        #expect(await waitUntil { !hub.channels[2].snapshot().isOnline })
        hub.endTake(take)
        let other = try FakePhone(id: "other")
        defer { other.stop() }
        other.connect(hub, code: code)
        #expect(await waitUntil { hub.channels[0].snapshot().deviceName == "Phone other" })
        #expect(hub.channels[0].snapshot().bufferMs < 1000)
    }

    @Test func placesWithVideoOfATakeAreNotGivenAway() async throws {
        let code = PairingCode.random()
        let hub = try await startHub(code: code)
        let phones = try (0..<HubServer.cameraCount).map { try FakePhone(id: "\($0)", width: 320, height: 240) }
        let new = try FakePhone(id: "new", width: 320, height: 240)
        defer { (phones + [new]).forEach { $0.stop() }; hub.stop() }
        for phone in phones { phone.connect(hub, code: code) }
        #expect(await waitUntil { hub.channels.allSatisfy { $0.snapshot().bufferMs > 300 } })
        let take = hub.beginTake(from: 0)
        phones.forEach { $0.link.stop() }
        #expect(await waitUntil { !hub.channels.contains { $0.snapshot().isOnline } })
        new.connect(hub, code: code)
        try await Task.sleep(for: .seconds(2))
        #expect(!hub.channels.contains { $0.snapshot().isOnline })
        // Nobody has to touch the phone.
        hub.endTake(take)
        #expect(await waitUntil { hub.channels.contains { $0.snapshot().isOnline && $0.snapshot().deviceName == "Phone new" } })
    }

    /// Whatever a paired device sends, the app must go on.
    @Test func hostileNumbersDoNoHarm() async throws {
        let code = PairingCode.random()
        let hub = try await startHub(code: code)
        defer { hub.stop() }
        final class Link: MessageLink {
            let onPing: @Sendable (Int64) -> Void
            init(_ onPing: @escaping @Sendable (Int64) -> Void) { self.onPing = onPing }
            func send(_ message: WireMessage) { if case .ping(let sent) = message { onPing(sent) } }
            func close() {}
            func closeAfterSending() {}
        }
        final class Box: @unchecked Sendable { var camera: HubServer.Browser?; var pings = 0 }
        let box = Box()
        let link = Link { sent in
            let now = HostClock.nowNs
            // Each question takes one answer.
            let (received, replied) = [(Int64.min, Int64.max), (now, now), (.max, .min), (now, now)][box.pings % 4]
            box.pings += 1
            box.camera?.receive(.pong(hubSentNs: sent, cameraReceivedNs: received, cameraSentNs: replied))
            // Never asked.
            box.camera?.receive(.pong(hubSentNs: .min, cameraReceivedNs: 0, cameraSentNs: 0))
        }
        let camera = hub.join(link, hello: Hello(deviceID: "x", name: String(repeating: "n", count: 5000)))
        box.camera = camera
        camera.receive(.format(VideoFormat(codec: .h264, width: .max, height: -1, parameterSets: [])))
        camera.receive(.format(VideoFormat(codec: .h264, width: 640, height: 360, parameterSets: [])))
        #expect(await waitUntil { hub.channels[0].snapshot().clockOffsetNs != nil })
        for (index, time) in [(UInt64(0), Int64.min), (.max, .max), (0, HostClock.nowNs + 3_600_000_000_000), (.max, HostClock.nowNs), (1, HostClock.nowNs + 1)] {
            camera.receive(.frame(WireFrame(index: index, ptsNs: time, isKeyframe: true, data: Data([0]))))
        }
        camera.receive(.status(CameraStatus(captureFPS: 7)))
        #expect(await waitUntil { hub.channels[0].snapshot().status.captureFPS == 7 })
        let info = hub.channels[0].snapshot(), frames = hub.channels[0].frames(after: .min, through: .max)
        #expect(info.deviceName?.count == 64 && info.width == 640)
        #expect(abs(info.clockOffsetNs ?? .max) < 1_000_000_000)
        // Only the two with a possible time.
        #expect(frames.count == 2)
    }

    @Test func extraCameraIsRejected() async throws {
        let code = PairingCode.random()
        let hub = try await startHub(code: code)
        let phones = try (0...HubServer.cameraCount).map { try FakePhone(id: "\($0)", width: 320, height: 240) }
        defer { phones.forEach { $0.stop() }; hub.stop() }
        for phone in phones.dropLast() { phone.connect(hub, code: code) }
        #expect(await waitUntil { hub.channels.allSatisfy { $0.snapshot().isOnline } })
        phones.last!.connect(hub, code: code)
        #expect(await waitUntil { if case .rejected = phones.last!.state { true } else { false } })
    }

    @Test func triggerFromPhoneReachesHub() async throws {
        let code = PairingCode.random()
        let counter = NSLock()
        nonisolated(unsafe) var presses = 0
        let hub = HubServer(name: "test", code: code, onTrigger: { counter.withLock { presses += 1 } })
        try hub.start(advertise: false)
        #expect(await waitUntil { (hub.port?.rawValue ?? 0) != 0 })
        let phone = try FakePhone(id: "p")
        defer { phone.stop(); hub.stop() }
        phone.connect(hub, code: code)
        #expect(await waitUntil { hub.channels[0].snapshot().isOnline })
        phone.link.sendTrigger()
        #expect(await waitUntil(2) { counter.withLock { presses == 1 } })
    }
}

@Test func takeStartsAfterCameraReturned() {
    let format = VideoFormat(codec: .hevc, width: 2, height: 2, parameterSets: [])
    func frame(_ ms: Int64, key: Bool) -> EncodedFrame {
        EncodedFrame(index: 0, hubNs: ms * 1_000_000, cameraPtsNs: 0, arrivalNs: 0, isKeyframe: key, format: format, data: Data([0]))
    }
    var frames = [frame(0, key: true), frame(16, key: false), frame(9_000, key: true), frame(9_016, key: false)]
    ShotWriter.dropLeadBeforeGap(&frames, start: 5_000_000_000)
    #expect(frames.map(\.hubNs) == [9_000_000_000, 9_016_000_000])
    // Without a gap the piece from the keyframe up to the window is needed for decoding.
    let whole = [frame(4_700, key: true), frame(4_990, key: false), frame(5_006, key: false)]
    frames = whole
    ShotWriter.dropLeadBeforeGap(&frames, start: 5_000_000_000)
    #expect(frames == whole)
}

/// Encodes synthetic frames; every call describes its picture in its own words.
private func encoded(width: Int, height: Int, fps: Double, from startMs: Int64, count: Int) throws -> [EncodedFrame] {
    let lock = NSLock()
    nonisolated(unsafe) var frames: [EncodedFrame] = []
    let encoder = try VideoEncoder(width: width, height: height, fps: fps) { format, frame in
        lock.withLock {
            frames.append(EncodedFrame(index: frame.index, hubNs: frame.ptsNs, cameraPtsNs: frame.ptsNs, arrivalNs: frame.ptsNs,
                                       isKeyframe: frame.isKeyframe, format: format, data: frame.data))
        }
    }
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
    let pixels = try #require(buffer)
    for index in 0..<count {
        while !encoder.encode(pixels, index: UInt64(index), ptsNs: (startMs + Int64(index) * 16) * 1_000_000) { usleep(1_000) }
    }
    encoder.finish()
    return lock.withLock { frames }
}

@Test func takeSurvivesNewEncoderAndKeepsLongerPartOfTurnedPhone() async throws {
    let one = try encoded(width: 640, height: 360, fps: 60, from: 0, count: 60)
    var two = try encoded(width: 640, height: 360, fps: 30, from: 1000, count: 40)
    // Another encoder may add a parameter set of its own.
    let sets = two[0].format.parameterSets
    if one[0].format == two[0].format {
        for index in two.indices { two[index].format.parameterSets = sets + [sets[sets.count - 1]] }
    }
    let turned = try encoded(width: 360, height: 640, fps: 60, from: 2000, count: 20)
    let kept = ShotWriter.longestPart(of: one + two + turned)
    #expect(kept.count == 100)
    #expect(ShotWriter.longestPart(of: turned + []).count == 20)
    let url = FileManager.default.temporaryDirectory.appending(path: "two-\(UUID().uuidString).mov")
    defer { try? FileManager.default.removeItem(at: url) }
    try await ShotWriter.writeMovie(kept, to: url)
    #expect(try await decodedFrameTimes(url).count == 100)
}

@Test func knowsFreeSpace() throws {
    #expect(try #require(ShotWriter.freeBytes(at: FileManager.default.temporaryDirectory)) > 0)
}

@Test func pairingCodeAcceptsHumanInput() {
    #expect(PairingCode("abcd-2345")?.value == "ABCD2345")
    #expect(PairingCode("abcd 234") == nil)
    #expect(PairingCode("ABCD0O1I") == nil)
    let code = PairingCode.random()
    #expect(PairingCode(code.formatted) == code)
}

@Test func busyEncoderSkipsFramesInsteadOfQueueing() throws {
    let count = NSLock()
    nonisolated(unsafe) var delivered = 0
    let encoder = try VideoEncoder(width: 1920, height: 1080, fps: 60) { _, _ in count.withLock { delivered += 1 } }
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_32BGRA,
                        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
    let pixels = try #require(buffer)
    // Submitted far faster than any encoder works.
    let accepted = (0..<200).count { encoder.encode(pixels, index: UInt64($0), ptsNs: Int64($0) * 16_000_000) }
    encoder.finish()
    #expect(accepted > 0 && accepted < 200)
    #expect(count.withLock { delivered } == accepted)
}

/// The system does this to an app that leaves the screen. Without noticing it a phone would never send video again.
@Test func noticesEncoderTakenAway() throws {
    let encoder = try VideoEncoder(width: 640, height: 360, fps: 60) { _, _ in }
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA,
                        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
    let pixels = try #require(buffer)
    #expect(encoder.encode(pixels, index: 0, ptsNs: 0))
    encoder.finish()
    #expect(!encoder.isBroken)
    encoder.breakForTest()
    for index in 1...90 where !encoder.isBroken {
        encoder.encode(pixels, index: UInt64(index), ptsNs: Int64(index) * 16_000_000)
        usleep(16_000)
    }
    #expect(encoder.isBroken)
}

/// A connection that hangs must not hold the camera: the next attempt often works at once.
@Test func givesUpSoonOnAMacThatDoesNotAnswer() async throws {
    final class Accepted: @unchecked Sendable { var connections: [NWConnection] = [] }
    let accepted = Accepted(), queue = DispatchQueue(label: "silent")
    let silent = try NWListener(using: .tcp)
    silent.newConnectionHandler = { accepted.connections.append($0); $0.start(queue: queue) }
    silent.start(queue: queue)
    defer { silent.cancel() }
    #expect(await waitUntil { (silent.port?.rawValue ?? 0) != 0 })
    let link = CameraLink(deviceID: "a", name: "A") { _ in } onCommand: { _ in }
    link.start(code: .random(), endpoint: .hostPort(host: "127.0.0.1", port: silent.port!))
    defer { link.stop() }
    #expect(await waitUntil(5.5) { queue.sync { accepted.connections.count } >= 2 })
}

/// Not a check by itself: feeds a running Mac app with five 1080p60 cameras, to watch its load.
/// FORMGRID_LOAD_CODE=<code from the app> FORMGRID_LOAD_SECONDS=45 FORMGRID_LOAD_CAMERAS=5 swift test --filter loadRunningApp
@Test(.enabled(if: ProcessInfo.processInfo.environment["FORMGRID_LOAD_CODE"] != nil))
func loadRunningApp() async throws {
    let environment = ProcessInfo.processInfo.environment
    let code = try #require(PairingCode(environment["FORMGRID_LOAD_CODE"] ?? ""))
    let count = Int(environment["FORMGRID_LOAD_CAMERAS"] ?? "") ?? HubServer.cameraCount
    let phones = try (1...count).map { try FakePhone(id: "load-\($0)", width: 1920, height: 1080) }
    defer { phones.forEach { $0.stop() } }
    phones.forEach { $0.search(code: code) }
    try await Task.sleep(for: .seconds(Double(environment["FORMGRID_LOAD_SECONDS"] ?? "") ?? 45))
    for phone in phones { if case .connected = phone.state {} else { Issue.record("\(phone.state)") } }
}

@Test func qrCodeCarriesPairingCode() throws {
    let code = PairingCode.random()
    let image = try CIImage(cgImage: #require(code.qrImage())).transformed(by: CGAffineTransform(scaleX: 10, y: 10))
    let detector = try #require(CIDetector(ofType: CIDetectorTypeQRCode, context: nil))
    let found = detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    #expect(found.compactMap(PairingCode.init(qrText:)) == [code])
    #expect(PairingCode(qrText: "https://example.com") == nil)
    #expect(PairingCode(qrText: code.value) == nil)
}

/// The way of agents to see without phones: a test camera, and the picture that is on the monitor.
@Test func testCameraShowsUpOnTheMonitor() async throws {
    let code = PairingCode.random(), hub = try await startHub(code: code)
    defer { hub.stop() }
    let player = DelayedPlayer(channels: hub.channels, delayNs: 500_000_000)
    #expect(try player.picture(camID: "cam_1") == nil)
    let camera = try TestCamera(number: 1, width: 640, height: 360, fps: 30)
    defer { camera.stop() }
    #expect(TestCamera.isTestCamera(deviceID: camera.deviceID) && !TestCamera.isTestCamera(deviceID: UUID().uuidString))
    try camera.connect(to: hub, code: code)
    var picture: CGImage?
    #expect(await waitUntil { picture = try? player.picture(camID: "cam_1"); return picture != nil })
    #expect(picture?.width == 640 && picture?.height == 360)
    #expect(hub.channels[0].snapshot().deviceName == "Test Camera 1")
}
