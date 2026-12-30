@testable import FluidVoice_Debug
import Foundation
import XCTest

/// The Model Context Protocol exchange itself, without recordings.
final class PichiAgentServerTests: XCTestCase {
    private var calls: [(tool: String, arguments: [String: Any])] = []

    func testHandshakeAnswersInTheClientsVersionAndOffersItsNewestToAnUnknownOne() throws {
        for version in PichiAgentServer.handshakeVersions {
            let result = try self.result(of: "initialize", ["protocolVersion": version, "capabilities": [:], "clientInfo": ["name": "fixture"]])
            XCTAssertEqual(result["protocolVersion"] as? String, version)
            XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])
            XCTAssertEqual((result["serverInfo"] as? [String: Any])?["name"] as? String, "pichi-voice")
            XCTAssertEqual(result["instructions"] as? String, "Fixture instructions")
        }
        XCTAssertEqual(try self.result(of: "initialize", ["protocolVersion": "1999-01-01"])["protocolVersion"] as? String, "2025-11-25")
        XCTAssertEqual(try self.result(of: "ping").count, 0)
        XCTAssertNil(self.server.answer(to: self.line(["jsonrpc": "2.0", "method": "notifications/initialized"])))
    }

    func testStatelessClientsNameTheirVersionInEveryRequest() throws {
        let metadata: [String: Any] = ["io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": [:]]
        let found = try self.result(of: "server/discover", ["_meta": metadata])
        XCTAssertEqual(found["supportedVersions"] as? [String], ["2026-07-28"])
        for (method, more) in [("tools/list", [:]), ("tools/call", ["name": "get_status"])] as [(String, [String: Any])] {
            let result = try self.result(of: method, more.merging(["_meta": metadata]) { $1 })
            XCTAssertEqual(result["resultType"] as? String, "complete", method)
        }
        XCTAssertEqual(try self.errorCode(of: "server/discover"), -32602)
        XCTAssertEqual(try self.errorCode(of: "initialize", ["_meta": metadata, "protocolVersion": "2026-07-28"]), -32601)
        XCTAssertEqual(try self.errorCode(of: "tools/list", ["_meta": metadata.merging(["io.modelcontextprotocol/protocolVersion": "2030-01-01"]) { $1 }]), -32022)
    }

    func testOnlyTheTranscribingToolIsOfferedAsOneThatChangesSomething() throws {
        let tools = try XCTUnwrap(self.result(of: "tools/list")["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["get_status", "list_records", "get_record", "transcribe_file", "get_live_meeting", "search_records"])
        for tool in tools {
            let annotations = try XCTUnwrap(tool["annotations"] as? [String: Any])
            let changes = tool["name"] as? String == "transcribe_file"
            XCTAssertEqual(annotations["readOnlyHint"] as? Bool, !changes, "\(tool["name"] ?? "")")
            XCTAssertEqual(annotations["idempotentHint"] as? Bool, !changes, "\(tool["name"] ?? "")")
            XCTAssertEqual(annotations["destructiveHint"] as? Bool, false, "Nothing is ever deleted or overwritten")
            XCTAssertEqual(annotations["openWorldHint"] as? Bool, false)
            XCTAssertEqual((tool["inputSchema"] as? [String: Any])?["additionalProperties"] as? Bool, false)
        }
    }

    func testCallsReachTheToolAndItsRefusalIsAResultNotAProtocolError() throws {
        let result = try self.result(of: "tools/call", ["name": "get_record", "arguments": ["id": "latest"]])
        XCTAssertEqual(self.calls.last?.arguments["id"] as? String, "latest")
        XCTAssertEqual((result["content"] as? [[String: Any]])?.first?["text"] as? String, "Refused\nin two lines")
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertEqual(try self.errorCode(of: "tools/call", ["name": "delete_record"]), -32602)
        XCTAssertEqual(try self.errorCode(of: "tools/call", ["name": "get_record", "arguments": ["latest"]]), -32602)
        XCTAssertEqual(self.calls.count, 1)
    }

    func testBrokenMessagesAreAnsweredWithTheirErrors() throws {
        for (text, code) in [("{", -32700), ("[]", -32600), ("7", -32600), (#"{"id":1,"method":"ping"}"#, -32600),
                             (#"{"jsonrpc":"2.0","id":true,"method":"ping"}"#, -32600), (#"{"jsonrpc":"2.0","id":1.5,"method":"ping"}"#, -32600),
                             (#"{"jsonrpc":"2.0","id":1}"#, -32600), (#"{"jsonrpc":"2.0","id":1,"method":"ping","params":[1]}"#, -32602),
                             (#"{"jsonrpc":"2.0","id":1,"method":"resources/list"}"#, -32601)] {
            XCTAssertEqual(try self.error(in: self.server.answer(to: Data(text.utf8)))["code"] as? Int, code, text)
        }
        for silent in ["", "  \r", #"{"jsonrpc":"2.0","id":4,"result":{}}"#] { XCTAssertNil(self.server.answer(to: Data(silent.utf8)), silent) }
    }

    func testMessagesArriveInAnyPiecesAndEachAnswerIsOneLine() {
        let call = self.line(["jsonrpc": "2.0", "id": "a", "method": "tools/call", "params": ["name": "get_record"]])
        let ping = self.line(["jsonrpc": "2.0", "id": "b", "method": "ping"])
        for size in [1, 7, 1000] {
            let written = self.exchange(call + Data("\n".utf8) + ping + Data("\n".utf8), piece: size)
            XCTAssertEqual(written.count, 2)
            XCTAssertTrue(written.allSatisfy { $0.last == 0x0A && $0.filter { $0 == 0x0A }.count == 1 })
        }
    }

    func testABrokenExchangeEndsTheServer() {
        let call = self.line(["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "get_record"]])
        XCTAssertEqual(self.exchange(call, piece: 9).count, 0, "The client left before finishing the line")
        XCTAssertTrue(self.calls.isEmpty)
        var writes = 0
        var pending = [call + Data("\n".utf8), call + Data("\n".utf8), call + Data("\n".utf8)]
        self.server.run(read: { pending.isEmpty ? nil : pending.removeFirst() }, write: { _ in writes += 1; return false })
        XCTAssertEqual(writes, 1, "Nobody listens any more")
        XCTAssertEqual(pending.count, 2)
    }

    func testAnEndlessLineIsRefusedOnceAndTheNextMessageIsAnswered() throws {
        let ping = self.line(["jsonrpc": "2.0", "id": "after", "method": "ping"])
        let written = self.exchange(Data(repeating: 0x61, count: 3 * PichiAgentServer.maximumMessageBytes) + Data("\n".utf8) + ping + Data("\n".utf8), piece: 65_536)
        XCTAssertEqual(written.count, 2)
        XCTAssertEqual(try self.error(in: written.first)["code"] as? Int, -32600)
        XCTAssertTrue(String(decoding: written.last ?? Data(), as: UTF8.self).contains("after"))
    }

    // MARK: - Fixtures

    private var server: PichiAgentServer {
        PichiAgentServer(title: "Fixture Voice", version: "1.0", instructions: "Fixture instructions",
                         tools: PichiAgentTools.catalogue(appName: "Fixture Voice")) { tool, arguments in
            self.calls.append((tool, arguments))
            return .init(text: "Refused\nin two lines", isError: true)
        }
    }

    private func exchange(_ input: Data, piece: Int) -> [Data] {
        var rest = input[...]
        var written: [Data] = []
        self.server.run(read: {
            guard !rest.isEmpty else { return nil }
            defer { rest = rest.dropFirst(piece) }
            return Data(rest.prefix(piece))
        }, write: { written.append($0); return true })
        return written
    }

    private func line(_ message: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: message) }

    private func answer(to method: String, _ parameters: [String: Any]?) throws -> Data {
        var message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": method]
        message["params"] = parameters
        return try XCTUnwrap(self.server.answer(to: self.line(message)))
    }

    private func result(of method: String, _ parameters: [String: Any]? = nil) throws -> [String: Any] {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: self.answer(to: method, parameters)) as? [String: Any])
        return try XCTUnwrap(object["result"] as? [String: Any], "\(object)")
    }

    private func error(in answer: Data?) throws -> [String: Any] {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(answer)) as? [String: Any])
        return try XCTUnwrap(object["error"] as? [String: Any], "\(object)")
    }

    private func errorCode(of method: String, _ parameters: [String: Any]? = nil) throws -> Int? {
        try self.error(in: self.answer(to: method, parameters))["code"] as? Int
    }
}
