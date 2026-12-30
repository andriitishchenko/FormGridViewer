import Foundation

/// The first lines of an HTTP/1.1 request. Bodies are not supported: the web page only needs GET.
public struct HTTPRequestHead: Equatable, Sendable {
    public static let maxLength = 16 * 1024
    public var method: String
    public var path: String
    /// Names are lowercase.
    public var headers: [String: String]

    /// Returns nil until the whole head has arrived.
    public init?(_ data: Data) throws {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
            if data.count > Self.maxLength { throw WebProtocolError.malformed }
            return nil
        }
        guard end.lowerBound - data.startIndex <= Self.maxLength,
              let text = String(data: data[..<end.lowerBound], encoding: .utf8) else { throw WebProtocolError.malformed }
        let lines = text.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[1].hasPrefix("/"), parts[2] == "HTTP/1.1" else { throw WebProtocolError.malformed }
        method = String(parts[0])
        path = String(parts[1].prefix { $0 != "?" })
        headers = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw WebProtocolError.malformed }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
    }

    /// Host with port, if it is safe to repeat in a response header.
    public var host: String? {
        guard let host = headers["host"], !host.isEmpty,
              host.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || "0123456789.-:[]".unicodeScalars.contains($0)) })
        else { return nil }
        return host
    }

    /// The client's key, when this is a WebSocket request from our own page. Pages of other sites are refused.
    public var webSocketKey: String? {
        guard method == "GET", headers["upgrade"]?.lowercased() == "websocket", headers["sec-websocket-version"] == "13",
              let host, headers["origin"] == "https://\(host)",
              let key = headers["sec-websocket-key"], Data(base64Encoded: key)?.count == 16 else { return nil }
        return key
    }
}

public enum WebProtocolError: Error { case malformed, tooLong }

public enum WebSocketMessage: Equatable, Sendable {
    case text(String), binary(Data), ping(Data), pong, close

    /// A server never masks its frames and never splits them.
    public func encoded() -> Data {
        let (opcode, payload): (UInt8, Data) = switch self {
        case .text(let text): (1, Data(text.utf8))
        case .binary(let data): (2, data)
        case .close: (8, Data())
        case .ping(let data): (9, data)
        case .pong: (10, Data())
        }
        return Self.frame(opcode, payload)
    }

    public static func pong(answering payload: Data) -> Data { frame(10, payload) }

    private static func frame(_ opcode: UInt8, _ payload: Data) -> Data {
        var frame = Data([0x80 | opcode])
        switch payload.count {
        case ..<126: frame.append(UInt8(payload.count))
        case ..<65_536:
            frame.append(126)
            withUnsafeBytes(of: UInt16(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        default:
            frame.append(127)
            withUnsafeBytes(of: UInt64(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        }
        return frame + payload
    }
}

/// Puts WebSocket messages together from the bytes a browser sends (RFC 6455).
public struct WebSocketParser: Sendable {
    /// Longest message accepted. May grow once the other side is trusted.
    public var maxLength: Int
    private var buffer: [UInt8] = []
    /// Opcode and collected data of a message that comes in several frames.
    private var partial: (opcode: UInt8, data: Data)?

    public init(maxLength: Int) { self.maxLength = maxLength }

    public mutating func append(_ data: Data) { buffer.append(contentsOf: data) }

    /// Returns nil when more bytes are needed.
    public mutating func next() throws -> WebSocketMessage? {
        while let (isFinal, opcode, payload) = try nextFrame() {
            if opcode >= 8 {
                guard isFinal, payload.count < 126 else { throw WebProtocolError.malformed }
                switch opcode {
                case 8: return .close
                case 9: return .ping(payload)
                case 10: return .pong
                default: throw WebProtocolError.malformed
                }
            }
            // A new message must not begin inside another one, and a continuation needs a beginning.
            guard opcode <= 2, (opcode == 0) == (partial != nil) else { throw WebProtocolError.malformed }
            if opcode != 0 { partial = (opcode, Data()) }
            guard (partial?.data.count ?? 0) + payload.count <= maxLength else { throw WebProtocolError.tooLong }
            partial?.data.append(payload)
            guard isFinal, let message = partial else { continue }
            partial = nil
            if message.opcode == 2 { return .binary(message.data) }
            guard let text = String(data: message.data, encoding: .utf8) else { throw WebProtocolError.malformed }
            return .text(text)
        }
        return nil
    }

    private mutating func nextFrame() throws -> (isFinal: Bool, opcode: UInt8, payload: Data)? {
        guard buffer.count >= 2 else { return nil }
        // Reserved bits belong to extensions, which are not offered. Browsers always mask.
        guard buffer[0] & 0x70 == 0, buffer[1] & 0x80 != 0 else { throw WebProtocolError.malformed }
        let short = Int(buffer[1] & 0x7F)
        let extra = short == 126 ? 2 : short == 127 ? 8 : 0
        guard buffer.count >= 2 + extra + 4 else { return nil }
        let length = extra == 0 ? UInt64(short) : buffer[2..<(2 + extra)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard length <= UInt64(maxLength) else { throw WebProtocolError.tooLong }
        let start = 2 + extra + 4, end = start + Int(length)
        guard buffer.count >= end else { return nil }
        let mask = Array(buffer[(start - 4)..<start])
        var payload = Data(buffer[start..<end])
        Self.unmask(&payload, with: mask)
        let first = buffer[0]
        buffer.removeFirst(end)
        return (first & 0x80 != 0, first & 0x0F, payload)
    }

    /// Eight bytes at a time. All video of all browsers passes here, and byte by byte two cameras kept a whole processor
    /// core busy in a debug build.
    private static func unmask(_ payload: inout Data, with mask: [UInt8]) {
        let wide = (mask + mask).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        payload.withUnsafeMutableBytes { bytes in
            var position = 0
            let whole = bytes.count - bytes.count % 8
            while position < whole {
                let value = bytes.loadUnaligned(fromByteOffset: position, as: UInt64.self) ^ wide
                bytes.storeBytes(of: value, toByteOffset: position, as: UInt64.self)
                position += 8
            }
            while position < bytes.count {
                bytes[position] ^= mask[position & 3]
                position += 1
            }
        }
    }
}
