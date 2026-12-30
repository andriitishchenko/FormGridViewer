import Foundation

/// Identifies a camera when it connects.
public struct Hello: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public var version: Int
    public var deviceID: String
    public var name: String

    public init(version: Int = Hello.currentVersion, deviceID: String, name: String) {
        self.version = version
        self.deviceID = deviceID
        self.name = name
    }
}

/// Everything a decoder needs before the first frame. The camera picks the codec it can encode in hardware.
public struct VideoFormat: Codable, Equatable, Sendable {
    public enum Codec: String, Codable, Sendable { case hevc, h264 }

    public var codec: Codec
    public var width: Int
    public var height: Int
    public var parameterSets: [Data]

    public init(codec: Codec, width: Int, height: Int, parameterSets: [Data]) {
        self.codec = codec
        self.width = width
        self.height = height
        self.parameterSets = parameterSets
    }

    /// Whether frames of both fit in one file.
    public func hasSamePicture(as other: VideoFormat) -> Bool {
        codec == other.codec && width == other.width && height == other.height
    }
}

/// An encoded frame as the camera sends it. `ptsNs` is on the camera's own clock.
public struct WireFrame: Equatable, Sendable {
    /// Grows by one per captured frame, so a gap means lost frames.
    public var index: UInt64
    public var ptsNs: Int64
    public var isKeyframe: Bool
    public var data: Data

    public init(index: UInt64, ptsNs: Int64, isKeyframe: Bool, data: Data) {
        self.index = index
        self.ptsNs = ptsNs
        self.isKeyframe = isKeyframe
        self.data = data
    }
}

public struct CameraStatus: Codable, Equatable, Sendable {
    public var captureFPS: Double
    public var captureDropped: Int
    public var isLocked: Bool
    /// `ProcessInfo.ThermalState` raw value: 0 nominal … 3 critical.
    public var thermalState: Int
    /// What a browser tells about itself, for the session log. Nothing depends on it.
    public var diagnostics: [String: String]?
    /// Lets the Mac adjust the stream. Older apps do not send it.
    public var load: CameraLoad?
    /// 0 to 1, and whether the phone is charged at the moment. Only the app on iPhone knows this.
    public var battery: Double?
    public var isCharging: Bool?
    /// Nil when this camera cannot zoom, and from older apps.
    public var zoom: CameraZoom?

    public init(captureFPS: Double = 0, captureDropped: Int = 0, isLocked: Bool = false, thermalState: Int = 0,
                diagnostics: [String: String]? = nil, load: CameraLoad? = nil,
                battery: Double? = nil, isCharging: Bool? = nil, zoom: CameraZoom? = nil) {
        self.zoom = zoom
        self.battery = battery
        self.isCharging = isCharging
        self.load = load
        self.diagnostics = diagnostics
        self.captureFPS = captureFPS
        self.captureDropped = captureDropped
        self.isLocked = isLocked
        self.thermalState = thermalState
    }
}

/// How close a camera is now and how close it can get. 1 is the picture without zoom.
public struct CameraZoom: Codable, Equatable, Sendable {
    /// More would only enlarge the pixels.
    public static let highest = 10.0

    public var factor: Double
    public var min: Double
    public var max: Double

    public init(factor: Double, min: Double, max: Double) {
        self.factor = factor
        self.min = min
        self.max = max
    }

    /// What can be chosen, or nil when there is no choice.
    public var range: ClosedRange<Double>? {
        let top = Swift.min(max, Self.highest)
        return min > 0 && min < top ? min...top : nil
    }

    public func nearest(to factor: Double) -> Double {
        guard let range else { return self.factor }
        return Swift.min(Swift.max(factor, range.lowerBound), range.upperBound)
    }
}

/// What matters more when a camera cannot give both.
public enum PictureMode: String, Codable, CaseIterable, Sendable {
    /// 60 fps, with 720p if needed.
    case smooth
    /// 1080p, with 30 fps if needed.
    case sharp
}

/// What the user wants from every camera. Phones have no controls of their own.
public struct CameraSettings: Equatable, Sendable {
    public var isLocked: Bool
    public var picture: PictureMode

    public init(isLocked: Bool = false, picture: PictureMode = .smooth) {
        self.isLocked = isLocked
        self.picture = picture
    }
}

public enum CameraCommand: Codable, Equatable, Sendable {
    case sendKeyframe
    case setLocked(Bool)
    /// Only for browsers and for apps that report their `load`: older apps do not know this command.
    case setStream(StreamTarget)
    /// Only for cameras that report their `zoom`: older apps do not know this command.
    case setZoom(Double)
    /// Only for browsers: load the page again.
    case reload
    case reject(reason: String)
}

public enum WireError: Error, Equatable {
    case badLength(Int)
    case unknownType(UInt8)
    case malformed
}

/// One message is `[UInt32 body length][UInt8 type][body]`, big endian.
public enum WireMessage: Equatable, Sendable {
    case hello(Hello)
    case format(VideoFormat)
    case frame(WireFrame)
    case ping(hubSentNs: Int64)
    case pong(hubSentNs: Int64, cameraReceivedNs: Int64, cameraSentNs: Int64)
    case status(CameraStatus)
    case command(CameraCommand)
    case trigger

    public static let headerLength = 5
    public static let maxBodyLength = 16 * 1024 * 1024

    public func encoded() throws -> Data {
        let type: UInt8
        var body = Data()
        switch self {
        case .hello(let value): type = 1; body = try JSONEncoder().encode(value)
        case .format(let value): type = 2; body = try JSONEncoder().encode(value)
        case .frame(let frame):
            type = 3
            body.reserveCapacity(17 + frame.data.count)
            body.appendInteger(frame.index)
            body.appendInteger(frame.ptsNs)
            body.append(frame.isKeyframe ? 1 : 0)
            body.append(frame.data)
        case .ping(let sent): type = 4; body.appendInteger(sent)
        case .pong(let sent, let received, let replied):
            type = 5
            body.appendInteger(sent)
            body.appendInteger(received)
            body.appendInteger(replied)
        case .status(let value): type = 6; body = try JSONEncoder().encode(value)
        case .command(let value): type = 7; body = try JSONEncoder().encode(value)
        case .trigger: type = 8
        }
        var message = Data(capacity: Self.headerLength + body.count)
        message.appendInteger(UInt32(body.count))
        message.append(type)
        message.append(body)
        return message
    }

    public static func parseHeader(_ data: Data) throws -> (type: UInt8, bodyLength: Int) {
        guard data.count == headerLength else { throw WireError.malformed }
        let length = Int(data.integer(at: 0, as: UInt32.self))
        guard length <= maxBodyLength else { throw WireError.badLength(length) }
        return (data[data.startIndex + 4], length)
    }

    /// Reads one whole message, header included, as a browser sends it.
    public init(whole data: Data) throws {
        let (type, length) = try Self.parseHeader(data.prefix(Self.headerLength))
        guard data.count == Self.headerLength + length else { throw WireError.malformed }
        try self.init(type: type, body: data.dropFirst(Self.headerLength))
    }

    public init(type: UInt8, body: Data) throws {
        func json<T: Decodable>(_ type: T.Type) throws -> T {
            do { return try JSONDecoder().decode(type, from: body) } catch { throw WireError.malformed }
        }
        func require(_ count: Int) throws {
            guard body.count == count else { throw WireError.malformed }
        }
        switch type {
        case 1: self = .hello(try json(Hello.self))
        case 2: self = .format(try json(VideoFormat.self))
        case 3:
            guard body.count > 17 else { throw WireError.malformed }
            self = .frame(WireFrame(
                index: body.integer(at: 0, as: UInt64.self),
                ptsNs: body.integer(at: 8, as: Int64.self),
                isKeyframe: body[body.startIndex + 16] == 1,
                data: Data(body.dropFirst(17))
            ))
        case 4:
            try require(8)
            self = .ping(hubSentNs: body.integer(at: 0, as: Int64.self))
        case 5:
            try require(24)
            self = .pong(
                hubSentNs: body.integer(at: 0, as: Int64.self),
                cameraReceivedNs: body.integer(at: 8, as: Int64.self),
                cameraSentNs: body.integer(at: 16, as: Int64.self)
            )
        case 6: self = .status(try json(CameraStatus.self))
        case 7: self = .command(try json(CameraCommand.self))
        case 8: self = .trigger
        default: throw WireError.unknownType(type)
        }
    }
}

private extension Data {
    mutating func appendInteger<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    func integer<T: FixedWidthInteger>(at offset: Int, as type: T.Type) -> T {
        var value = T.zero
        _ = Swift.withUnsafeMutableBytes(of: &value) { target in
            copyBytes(to: target, from: (startIndex + offset)..<(startIndex + offset + MemoryLayout<T>.size))
        }
        return T(bigEndian: value)
    }
}
