import Foundation

/// The Model Context Protocol server behind `pichivoice mcp`: one JSON-RPC message per line on
/// standard input, one answer per line on standard output. No port is opened, and the application
/// does not have to run.
///
/// Serves both generations of the protocol. Clients up to 2025-11-25 open with `initialize`;
/// from 2026-07-28 there is no handshake, every request names its version in `_meta`, and
/// `server/discover` describes the server. Only the tool methods are offered, so this small
/// implementation needs no package in the project shared with the parent.
nonisolated struct PichiAgentServer {
    struct Tool {
        var name: String
        var title: String
        var description: String
        /// JSON Schema properties of the arguments. Unknown arguments are refused by the tool itself.
        var properties: [String: Any]
        var required: [String] = []
        /// False for a tool that changes something, such as saving a transcription in the history.
        var readOnly = true
    }

    struct Answer: Equatable {
        var text: String
        var isError = false
    }

    static let serverName = "pichi-voice"
    static let statelessVersion = "2026-07-28"
    /// Newest first: the first one is offered to a client that asks for a version unknown here.
    static let handshakeVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let maximumMessageBytes = 1024 * 1024

    private static let versionKey = "io.modelcontextprotocol/protocolVersion"
    private static let capabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
    private static let serverInfoKey = "io.modelcontextprotocol/serverInfo"

    var title: String
    var version: String
    var instructions: String
    var tools: [Tool]
    var call: (_ tool: String, _ arguments: [String: Any]) -> Answer

    private struct ProtocolError: Error {
        var code: Int
        var message: String
        var data: [String: Any]?
    }

    // MARK: - Messages

    /// The answer to one line, or nil for a notification, a client's response or an empty line.
    func answer(to line: Data) -> Data? {
        guard line.contains(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D }) else { return nil }
        guard let value = try? JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed]) else {
            return self.failure(id: NSNull(), .init(code: -32700, message: "The message is not valid JSON."))
        }
        guard let message = value as? [String: Any] else {
            return self.failure(id: NSNull(), .init(code: -32600, message: "Send one JSON-RPC object per line. Batches are not supported."))
        }
        let id = message["id"].flatMap(Self.requestID)
        guard message["jsonrpc"] as? String == "2.0" else {
            return self.failure(id: id ?? NSNull(), .init(code: -32600, message: "The message is not JSON-RPC 2.0."))
        }
        guard let method = message["method"] as? String else {
            // A client's response to a request; this server sends none, so there is nothing to match.
            if message["result"] != nil || message["error"] != nil { return nil }
            return self.failure(id: id ?? NSNull(), .init(code: -32600, message: "The message names no method."))
        }
        guard message["id"] != nil else { return nil }
        guard let id else {
            return self.failure(id: NSNull(), .init(code: -32600, message: "A request id is a string or a whole number."))
        }
        do {
            return try self.encode(["jsonrpc": "2.0", "id": id, "result": self.result(of: method, message["params"])])
        } catch let error as ProtocolError {
            return self.failure(id: id, error)
        } catch {
            return self.failure(id: id, .init(code: -32603, message: "The request could not be answered."))
        }
    }

    /// A JSON boolean also arrives as NSNumber and must not pass for a number.
    private static func requestID(_ value: Any) -> Any? {
        if value is String { return value }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number) else { return nil }
        return number
    }

    private func result(of method: String, _ rawParameters: Any?) throws -> [String: Any] {
        guard rawParameters == nil || rawParameters is [String: Any] else {
            throw ProtocolError(code: -32602, message: "params must be an object.")
        }
        let parameters = rawParameters as? [String: Any] ?? [:]
        let metadata = parameters["_meta"] as? [String: Any]
        let isStateless = metadata?[Self.versionKey] != nil || method == "server/discover"
        if isStateless {
            guard let requested = metadata?[Self.versionKey] as? String, metadata?[Self.capabilitiesKey] is [String: Any] else {
                throw ProtocolError(code: -32602, message: "_meta must name the protocol version and the client's capabilities.")
            }
            guard requested == Self.statelessVersion else {
                throw ProtocolError(code: -32022, message: "Unsupported protocol version.",
                                    data: ["supported": [Self.statelessVersion], "requested": requested])
            }
        }
        var result: [String: Any]
        switch method {
        case "initialize" where !isStateless:
            guard let requested = parameters["protocolVersion"] as? String else {
                throw ProtocolError(code: -32602, message: "initialize needs protocolVersion.")
            }
            result = [
                "protocolVersion": Self.handshakeVersions.contains(requested) ? requested : Self.handshakeVersions[0],
                "capabilities": self.capabilities, "serverInfo": self.serverInfo, "instructions": self.instructions,
            ]
        case "ping" where !isStateless:
            result = [:]
        case "server/discover":
            result = ["supportedVersions": [Self.statelessVersion], "capabilities": self.capabilities,
                      "instructions": self.instructions]
            result.merge(Self.cacheHint) { $1 }
        case "tools/list":
            // All tools fit one page, so no cursor was ever handed out.
            guard parameters["cursor"] == nil else { throw ProtocolError(code: -32602, message: "Unknown cursor.") }
            result = ["tools": self.tools.map(Self.description)]
            if isStateless { result.merge(Self.cacheHint) { $1 } }
        case "tools/call":
            result = try self.callResult(parameters)
        default:
            throw ProtocolError(code: -32601, message: "Unknown method \(method.prefix(100)).")
        }
        if isStateless {
            result["resultType"] = "complete"
            result["_meta"] = [Self.serverInfoKey: self.serverInfo]
        }
        return result
    }

    private func callResult(_ parameters: [String: Any]) throws -> [String: Any] {
        guard let name = parameters["name"] as? String, self.tools.contains(where: { $0.name == name }) else {
            throw ProtocolError(code: -32602, message: "Unknown tool.")
        }
        let arguments = parameters["arguments"]
        guard arguments == nil || arguments is NSNull || arguments is [String: Any] else {
            throw ProtocolError(code: -32602, message: "arguments must be an object.")
        }
        let answer = self.call(name, arguments as? [String: Any] ?? [:])
        return ["content": [["type": "text", "text": answer.text]], "isError": answer.isError]
    }

    // MARK: - Descriptions

    private var capabilities: [String: Any] { ["tools": [String: Any]()] }
    private var serverInfo: [String: Any] { ["name": Self.serverName, "title": self.title, "version": self.version] }
    /// The description holds nothing about the user and changes only with an update of the application.
    private static var cacheHint: [String: Any] { ["ttlMs": 300_000, "cacheScope": "public"] }

    private static func description(_ tool: Tool) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": tool.properties, "additionalProperties": false]
        if !tool.required.isEmpty { schema["required"] = tool.required }
        return [
            "name": tool.name, "title": tool.title, "description": tool.description, "inputSchema": schema,
            "annotations": ["title": tool.title, "readOnlyHint": tool.readOnly, "destructiveHint": false,
                            "idempotentHint": tool.readOnly, "openWorldHint": false],
        ]
    }

    // MARK: - Encoding

    private func failure(id: Any, _ error: ProtocolError) -> Data? {
        var object: [String: Any] = ["code": error.code, "message": error.message]
        if let data = error.data { object["data"] = data }
        return try? self.encode(["jsonrpc": "2.0", "id": id, "error": object])
    }

    /// JSON escapes line breaks inside strings, so an answer always stays on its own line.
    private func encode(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) + Data([0x0A])
    }
}

// MARK: - Exchange

extension PichiAgentServer {
    /// Answers messages until the client closes its end. An unfinished last line is not a message:
    /// the client went away while writing it. `read` returns nil at the end of input and `write`
    /// false when nobody listens any more.
    func run(read: () -> Data?, write: (Data) -> Bool) {
        var pending = Data()
        var isSkipping = false
        while let chunk = read() {
            pending.append(chunk)
            while let end = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[pending.startIndex..<end])
                pending = Data(pending[pending.index(after: end)...])
                if isSkipping { isSkipping = false; continue }
                // One request can decode hundreds of recordings; release them before waiting for the next.
                let answer = autoreleasepool {
                    line.count > Self.maximumMessageBytes ? self.oversized : self.answer(to: line)
                }
                if let answer, !write(answer) { return }
            }
            if pending.count > Self.maximumMessageBytes {
                if !isSkipping, let answer = self.oversized, !write(answer) { return }
                isSkipping = true
                pending = Data()
            }
        }
    }

    private var oversized: Data? {
        self.failure(id: NSNull(), .init(code: -32600, message: "The message is too long."))
    }

    /// The process's own standard streams. A client that disappears must end the server, not leave
    /// it behind: a closed input ends the loop, and a closed output fails the write instead of killing it.
    func runOnStandardStreams() {
        signal(SIGPIPE, SIG_IGN)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        self.run(read: {
            while true {
                let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
                if count > 0 { return Data(buffer[0..<count]) }
                if count < 0, errno == EINTR { continue }
                return nil
            }
        }, write: { data in
            data.withUnsafeBytes { bytes in
                guard let start = bytes.baseAddress else { return true }
                var written = 0
                while written < bytes.count {
                    let count = Darwin.write(STDOUT_FILENO, start + written, bytes.count - written)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { return false }
                    written += count
                }
                return true
            }
        })
    }
}
