import Foundation

/// An error that says what to do instead.
public struct AgentError: LocalizedError {
    public var errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

/// What a tool gives back: text, which is JSON where there is something to read out of it, and maybe a picture.
public struct ToolResult: Equatable, Sendable {
    public var text: String
    public var jpeg: Data?
    public var isError: Bool

    public init(text: String, jpeg: Data? = nil, isError: Bool = false) {
        self.text = text
        self.jpeg = jpeg
        self.isError = isError
    }

    var json: JSONValue {
        .compact(["text": .string(text), "jpeg": jpeg.map { .string($0.base64EncodedString()) }, "error": .bool(isError)])
    }

    init?(json: JSONValue) {
        guard let text = json["text"]?.string else { return nil }
        self.init(text: text, jpeg: json["jpeg"]?.string.flatMap { Data(base64Encoded: $0) }, isError: json["error"]?.bool ?? false)
    }
}

/// The Model Context Protocol, one JSON message per line. The tools run elsewhere: `call`.
public final class MCPServer: Sendable {
    public typealias Caller = @Sendable (_ tool: String, _ arguments: JSONValue) async -> ToolResult
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    private let version: String
    private let call: Caller

    /// `version` is the one of the app.
    public init(version: String, call: @escaping Caller) {
        self.version = version
        self.call = call
    }

    /// The answer to one message; nil when there is none to give.
    public func answer(_ line: Data) async -> Data? {
        guard let message = try? JSONValue(parsing: line) else { return Self.failure(.null, -32700, "Not JSON").data }
        // Several at once, as version 2025-03-26 allows.
        if let batch = message.array, !batch.isEmpty {
            var answers: [JSONValue] = []
            for message in batch { if let answer = await answer(message) { answers.append(answer) } }
            return answers.isEmpty ? nil : JSONValue.array(answers).data
        }
        return await answer(message)?.data
    }

    private func answer(_ message: JSONValue) async -> JSONValue? {
        guard let method = message["method"]?.string else {
            // Answers to requests that are never made here, or nonsense.
            return message["result"] != nil || message["error"] != nil ? nil : Self.failure(message["id"] ?? .null, -32600, "Not a request")
        }
        guard let id = message["id"] else { return nil }
        let parameters = message["params"] ?? [:]
        switch method {
        case "initialize":
            let asked = parameters["protocolVersion"]?.string ?? ""
            return Self.success(id, [
                "protocolVersion": .string(Self.versions.contains(asked) ? asked : Self.versions[0]), "capabilities": ["tools": [:]],
                "serverInfo": ["name": "formgrid", "title": "FormGrid", "version": .string(version)],
                "instructions": .string(AgentTool.instructions)
            ])
        case "ping": return Self.success(id, [:])
        case "tools/list": return Self.success(id, ["tools": .array(AgentTool.all.map(\.json))])
        case "tools/call":
            guard let tool = parameters["name"]?.string.flatMap(AgentTool.named) else { return Self.failure(id, -32602, "No such tool") }
            let arguments = parameters["arguments"] ?? [:]
            var result: ToolResult
            do {
                try tool.check(arguments)
                result = await call(tool.name, arguments)
            } catch { result = ToolResult(text: error.localizedDescription, isError: true) }
            var content: [JSONValue] = [["type": "text", "text": .string(result.text)]]
            if let jpeg = result.jpeg {
                content.append(["type": "image", "mimeType": "image/jpeg", "data": .string(jpeg.base64EncodedString())])
            }
            return Self.success(id, ["content": .array(content), "isError": .bool(result.isError)])
        default: return Self.failure(id, -32601, "No method \(method)")
        }
    }

    private static func success(_ id: JSONValue, _ result: JSONValue) -> JSONValue { ["jsonrpc": "2.0", "id": id, "result": result] }
    private static func failure(_ id: JSONValue, _ code: Int, _ message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]]
    }

    /// Serves standard input and output until the input ends. A call that waits does not hold up the others.
    public func serveStandardIO() async {
        let output = NSLock()
        await withTaskGroup(of: Void.self) { group in
            for await line in Self.lines(.standardInput) where !line.isEmpty {
                group.addTask {
                    guard let answer = await self.answer(line) else { return }
                    output.withLock { try? FileHandle.standardOutput.write(contentsOf: answer + [0x0A]) }
                }
            }
            // Calls under way still get their answer.
            await group.waitForAll()
        }
    }

    static func lines(_ handle: FileHandle) -> AsyncStream<Data> {
        AsyncStream { stream in
            Thread.detachNewThread {
                var rest = Data()
                while case let part = handle.availableData, !part.isEmpty {
                    var new = part[...]
                    while let end = new.firstIndex(of: 0x0A) {
                        stream.yield(rest + new[..<end])
                        rest = Data()
                        new = new[(end + 1)...]
                    }
                    rest.append(new)
                }
                if !rest.isEmpty { stream.yield(rest) }
                stream.finish()
            }
        }
    }
}
