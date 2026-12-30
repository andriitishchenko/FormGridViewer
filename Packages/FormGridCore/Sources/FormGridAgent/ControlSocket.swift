import Darwin
import Foundation

/// How `FormGridViewer mcp` reaches the running app: a socket file that only this user can open. One call per connection,
/// JSON in both directions, each message ended by a zero byte.
public enum ControlSocket {
    private static let limit = 64 * 1024 * 1024

    private static func with<T>(_ url: URL, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(url.path.utf8)
        guard path.count < MemoryLayout.size(ofValue: address.sun_path) else { throw AgentError("The path is too long for a socket: \(url.path)") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    private static func isOurUser(_ socket: Int32) -> Bool {
        var user = uid_t.max, group = gid_t.max
        return getpeereid(socket, &user, &group) == 0 && user == getuid()
    }

    /// False when the other side has left already. Without SO_NOSIGPIPE an answer to nobody would end the whole app.
    private static func prepare(_ socket: Int32, timeout seconds: Int) -> Bool {
        var on: Int32 = 1, time = timeval(tv_sec: seconds, tv_usec: 0)
        guard setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else { return false }
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
        _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
        return true
    }

    /// Nil on an error, a timeout or too much.
    private static func readMessage(_ socket: Int32) -> JSONValue? {
        var message = Data(), buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while message.last != 0 {
            let count = read(socket, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0, message.count < limit else { return nil }
            message.append(contentsOf: buffer[0..<count])
        }
        return try? JSONValue(parsing: message.dropLast())
    }

    private static func write(_ message: JSONValue, to socket: Int32) -> Bool {
        (message.data + [0]).withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.write(socket, bytes.baseAddress! + sent, bytes.count - sent)
                if count < 0 { if errno == EINTR { continue }; return false }
                sent += count
            }
            return true
        }
    }

    /// Whether an app listens there.
    public static func isOpen(_ url: URL) throws -> Bool {
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(socket) }
        return try with(url, { connect(socket, $0, $1) }) == 0
    }

    /// The app's side.
    public final class Listener: Sendable {
        private let socket: Int32

        /// Fails when another copy of the app listens there.
        public init(at url: URL, call: @escaping MCPServer.Caller) throws {
            if try ControlSocket.isOpen(url) { throw AgentError("Another copy of FormGrid is open: agents reach that one.") }
            unlink(url.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            // Nobody can connect before `listen`, so nobody meets the file with wider rights.
            guard try ControlSocket.with(url, { bind(socket, $0, $1) }) == 0, chmod(url.path, 0o600) == 0, listen(socket, 16) == 0 else {
                let reason = String(cString: strerror(errno))
                close(socket)
                throw AgentError("Agents cannot connect: \(reason)")
            }
            _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
            self.socket = socket
            Thread.detachNewThread {
                while true {
                    let peer = accept(socket, nil, nil)
                    if peer < 0 {
                        if errno == EBADF || errno == EINVAL { return }
                        usleep(100_000)
                        continue
                    }
                    guard ControlSocket.isOurUser(peer), ControlSocket.prepare(peer, timeout: 10) else { close(peer); continue }
                    DispatchQueue.global().async {
                        guard let request = ControlSocket.readMessage(peer), let tool = request["tool"]?.string else { close(peer); return }
                        Task {
                            let result = await call(tool, request["arguments"] ?? [:])
                            _ = ControlSocket.write(result.json, to: peer)
                            close(peer)
                        }
                    }
                }
            }
        }

        deinit {
            shutdown(socket, SHUT_RDWR)
            close(socket)
        }
    }

    /// The agent's side. Blocks until the answer is there. Nil when nobody listens.
    public static func call(_ url: URL, tool: String, arguments: JSONValue) throws -> ToolResult? {
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(socket) }
        // An export of a long take needs its time.
        guard prepare(socket, timeout: 600), try with(url, { connect(socket, $0, $1) }) == 0, isOurUser(socket) else { return nil }
        guard write(["tool": .string(tool), "arguments": arguments], to: socket),
              let answer = readMessage(socket).flatMap(ToolResult.init(json:)) else {
            throw AgentError("FormGrid did not answer; it may have quit")
        }
        return answer
    }
}
