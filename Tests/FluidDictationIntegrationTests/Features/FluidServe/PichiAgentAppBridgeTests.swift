@testable import FluidVoice_Debug
import Foundation
import XCTest

/// What the helper sends to the running app to have a file transcribed, and what it tells the agent when that fails.
final class PichiAgentAppBridgeTests: XCTestCase {
    private func bridge(
        _ preferences: [String: Any] = ["LocalAPIEnabled": true],
        send: @escaping (URLRequest) throws -> (status: Int, body: Data)
    ) -> PichiAgentAppBridge {
        PichiAgentAppBridge(preference: { preferences[$0] }, appName: "Fixture Voice", send: send)
    }

    private func body(_ text: String) -> Data { Data(text.utf8) }

    func testItAsksTheLocalAPIOnTheLoopbackAddressAndSaysAnAgentAsked() throws {
        var seen: URLRequest?
        let id = UUID()
        let bridge = self.bridge(["LocalAPIEnabled": true, "LocalAPIPort": 48_001]) { request in
            seen = request
            return (200, self.body(#"{"id":"\#(id.uuidString)","fileName":"a.ogg","text":"Привет","durationSeconds":3.5,"provider":"x","origin":"agent","savedToHistory":true}"#))
        }
        let reply = try bridge.transcribe(path: "/Users/x/a.ogg")
        XCTAssertEqual(reply, .init(id: id, fileName: "a.ogg", text: "Привет", durationSeconds: 3.5, savedToHistory: true))
        let request = try XCTUnwrap(seen)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:48001/v1/file-transcriptions")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertGreaterThan(request.timeoutInterval, 3600, "A long recording takes a long time")
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: String])
        XCTAssertEqual(payload, ["path": "/Users/x/a.ogg", "client": "agent"])
    }

    func testTheDefaultPortIsUsedUnlessTheAppSetAValidOne() throws {
        for value: Any? in [nil, 0, 70_000, "47733", true] {
            var url: String?
            var preferences: [String: Any] = ["LocalAPIEnabled": true]
            preferences["LocalAPIPort"] = value
            _ = try? self.bridge(preferences) { request in url = request.url?.absoluteString; return (500, Data()) }.transcribe(path: "/a")
            XCTAssertEqual(url, "http://127.0.0.1:47733/v1/file-transcriptions", "\(String(describing: value))")
        }
    }

    func testWithTheLocalAPIOffNothingIsSentAndTheUserIsTold() {
        for preferences in [[:], ["LocalAPIEnabled": false], ["LocalAPIEnabled": "YES"], ["LocalAPIEnabled": 1]] as [[String: Any]] {
            var sent = 0
            XCTAssertThrowsError(try self.bridge(preferences) { _ in sent += 1; return (200, Data()) }.transcribe(path: "/a")) {
                let message = ($0 as? PichiAgentAppBridge.Failure)?.message ?? ""
                XCTAssertTrue(message.contains("Settings > AI Agents"), message)
                XCTAssertTrue(message.contains("Turn on"), message)
            }
            XCTAssertEqual(sent, 0, "\(preferences)")
        }
    }

    func testEachWayTheAppCanAnswerBecomesASentenceAnAgentCanActOn() {
        let cases: [(Result<(status: Int, body: Data), Error>, String)] = [
            (.success((409, self.body(#"{"error":"Another file is being transcribed."}"#))), "busy"),
            (.success((503, Data())), "switching its profile"),
            (.success((415, self.body(#"{"error":"This file type is not supported."}"#))), "This file type is not supported."),
            (.success((404, self.body(#"{"error":"There is no file at that path."}"#))), "There is no file at that path."),
            (.success((500, Data())), "status 500"),
            (.success((200, self.body("not json"))), "Update the plugin and the application"),
            (.failure(URLError(.cannotConnectToHost)), "is not running"),
            (.failure(URLError(.timedOut)), "still finish in Fixture Voice"),
            (.failure(URLError(.notConnectedToInternet)), "local network"),
        ]
        for (answer, expected) in cases {
            XCTAssertThrowsError(try self.bridge { _ in try answer.get() }.transcribe(path: "/a")) {
                let message = ($0 as? PichiAgentAppBridge.Failure)?.message ?? ""
                XCTAssertTrue(message.contains(expected), "\(expected): \(message)")
            }
        }
    }
}
