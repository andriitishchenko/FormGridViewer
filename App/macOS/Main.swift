import AppKit
import FormGridAgent

/// The app, or with the argument `mcp` the way of agents into it: a server on standard input and output.
@main
enum Main {
    static func main() async {
        if CommandLine.arguments.dropFirst().first == "mcp" {
            signal(SIGPIPE, SIG_IGN)
            await MCPServer(version: Updates.installed, call: callApp).serveStandardIO()
        } else {
            FormGridViewerApp.main()
        }
    }

    /// Calls the running app. Opens it when it is closed.
    @Sendable private static func callApp(_ tool: String, _ arguments: JSONValue) async -> ToolResult {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(returning: Result { try callAndWait(tool, arguments) }.agentAnswer)
            }
        }
    }

    private static func callAndWait(_ tool: String, _ arguments: JSONValue) throws -> ToolResult {
        if let result = try ControlSocket.call(AppHome.agentSocket, tool: tool, arguments: arguments) { return result }
        try opening.withLock { try openApp() }
        guard let result = try ControlSocket.call(AppHome.agentSocket, tool: tool, arguments: arguments) else { throw noAnswer }
        return result
    }

    /// Calls come in parallel, and only the first one may open the app.
    private static let opening = NSLock()
    private static var noAnswer: AgentError { AgentError("FormGrid was opened but does not answer. Ask the user to look at it.") }

    /// Returns when the app can be called.
    private static func openApp() throws {
        if try ControlSocket.isOpen(AppHome.agentSocket) { return }
        let open = Process()
        open.executableURL = URL(filePath: "/usr/bin/open")
        // A second copy only for a folder of its own: the user may have the app open.
        let home = AppHome.test.map { ["-n", "--env", "FORMGRID_HOME=\($0.path)"] } ?? []
        open.arguments = ["-g"] + home + [Bundle.main.bundlePath]
        // Standard output belongs to the protocol.
        open.standardOutput = FileHandle.nullDevice
        try open.run()
        for _ in 0..<80 {
            usleep(250_000)
            if try ControlSocket.isOpen(AppHome.agentSocket) { return }
        }
        throw noAnswer
    }
}

extension Result where Success == ToolResult {
    var agentAnswer: ToolResult {
        switch self {
        case .success(let result): result
        case .failure(let error): ToolResult(text: error.localizedDescription, isError: true)
        }
    }
}
