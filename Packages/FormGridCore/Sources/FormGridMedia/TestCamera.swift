import FormGridCore
import Foundation
import Network

/// A camera without a phone: films a synthetic picture and sends it to the hub as the iPhone app does.
public final class TestCamera: Sendable {
    public let number: Int
    public var deviceID: String { Self.prefix + "\(number)" }
    private static let prefix = "test-camera-"
    public static func isTestCamera(deviceID: String) -> Bool { deviceID.hasPrefix(prefix) }
    private let link: CameraLink
    private let camera: SyntheticCamera

    public init(number: Int, width: Int, height: Int, fps: Double) throws {
        final class Counter: @unchecked Sendable { var index: UInt64 = 0 }
        let counter = Counter()
        self.number = number
        let link = CameraLink(deviceID: Self.prefix + "\(number)", name: "Test Camera \(number)") { _ in } onCommand: { _ in }
        // Used only on the queue of the synthetic camera.
        nonisolated(unsafe) let encoder = try VideoEncoder(width: width, height: height, fps: fps) { format, frame in
            link.send(frame, format: format)
        }
        self.link = link
        camera = SyntheticCamera(width: width, height: height, fps: fps) { buffer, time in
            counter.index += 1
            encoder.encode(buffer, index: counter.index, ptsNs: time)
        }
    }

    public func connect(to hub: HubServer, code: PairingCode) throws {
        guard let port = hub.port, port.rawValue != 0 else { throw MediaError("The network is not ready yet") }
        link.start(code: code, endpoint: .hostPort(host: "127.0.0.1", port: port))
    }

    public func stop() {
        camera.stop()
        link.stop()
    }
}
