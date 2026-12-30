import Foundation
import Testing
@testable import FormGridAgent

private func ask(_ server: MCPServer, _ message: JSONValue) async throws -> JSONValue {
    try JSONValue(parsing: #require(await server.answer(message.data)))
}

@Test func introducesItselfAndListsTools() async throws {
    let server = MCPServer(version: "1.2.3") { _, _ in ToolResult(text: "") }
    let hello = try await ask(server, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]])
    #expect(hello["result"]?["protocolVersion"] == "2025-06-18")
    #expect(hello["result"]?["serverInfo"]?["version"] == "1.2.3")
    let unknown = try await ask(server, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "1999-01-01"]])
    #expect(unknown["result"]?["protocolVersion"] == "2025-11-25")
    let tools = try await ask(server, ["jsonrpc": "2.0", "id": 2, "method": "tools/list"])["result"]?["tools"]?.array ?? []
    #expect(tools.count == AgentTool.all.count)
    #expect(Set(tools.compactMap { $0["name"]?.string }).count == tools.count)
    #expect(await server.answer(JSONValue.object(["method": "notifications/initialized"]).data) == nil)
    #expect(try await ask(server, ["id": 3, "method": "nonsense"])["error"]?["code"] == -32601)
    #expect(try JSONValue(parsing: #require(await server.answer(Data("{".utf8))))["error"]?["code"] == -32700)
}

@Test func checksArgumentsBeforeTheCall() async throws {
    let server = MCPServer(version: "1") { tool, arguments in ToolResult(text: "\(tool) \(arguments.text)", jpeg: Data([1, 2])) }
    func call(_ name: String, _ arguments: JSONValue) async throws -> JSONValue {
        try await ask(server, ["id": 1, "method": "tools/call", "params": ["name": .string(name), "arguments": arguments]])
    }
    let good = try await call("view_live", ["camera": "cam_2"])["result"]
    #expect(good?["isError"] == false)
    #expect(good?["content"]?.array?.first?["text"] == #"view_live {"camera":"cam_2"}"#)
    #expect(good?["content"]?.array?.last?["data"] == "AQI=")
    for (name, arguments) in [
        ("view_live", [:]), ("view_live", ["camera": "cam_6"]), ("view_live", ["camera": "cam_1", "more": 1]),
        ("change_settings", ["delay_seconds": .double(15.5)]), ("change_settings", ["delay_seconds": "5"]),
        ("trash_takes", ["takes": []]), ("trash_takes", ["takes": [1]]),
        ("align", ["take": "a", "camera": "cam_1", "frame_offset": .double(1.5)]),
        ("add_drawing", ["take": "a", "camera": "cam_1", "kind": "marker", "points": [["x": 1]]]),
        ("add_drawing", ["take": "a", "camera": "cam_1", "kind": "marker", "points": [["x": .double(1e300), "y": 1]]])
    ] as [(String, JSONValue)] {
        #expect(try await call(name, arguments)["result"]?["isError"] == true, "\(name) \(arguments.text)")
    }
    #expect(try await call("format_disk", [:])["error"]?["code"] == -32602)
}

@Test func socketCarriesCallsForThisUserOnly() throws {
    // Short: the path of a socket has at most 103 characters.
    let url = URL(filePath: "/tmp/formgrid-\(UUID().uuidString.prefix(8)).sock")
    defer { try? FileManager.default.removeItem(at: url) }
    #expect(try ControlSocket.call(url, tool: "a", arguments: [:]) == nil)
    #expect(try !ControlSocket.isOpen(url))
    let picture = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0) })
    let listener = try ControlSocket.Listener(at: url) { tool, arguments in ToolResult(text: tool + arguments.text, jpeg: picture) }
    defer { withExtendedLifetime(listener) {} }
    #expect(try ControlSocket.isOpen(url))
    #expect(try ControlSocket.call(url, tool: "a", arguments: ["b": 1]) == ToolResult(text: #"a{"b":1}"#, jpeg: picture))
    #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
    #expect(throws: AgentError.self) { _ = try ControlSocket.Listener(at: url) { _, _ in ToolResult(text: "") } }
}
