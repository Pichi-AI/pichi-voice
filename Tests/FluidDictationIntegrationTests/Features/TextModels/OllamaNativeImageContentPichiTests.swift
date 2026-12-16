@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: the standard on-device Ollama connection takes images through native chat, as base64 strings next to
/// the text. Only inline data URLs can be sent, because the local server never fetches a remote image, and
/// any other content part is refused before a request exists.
final class OllamaNativeImageContentPichiTests: XCTestCase {
    private static let base = "http://localhost:11434/v1"

    private func request(parts: [[String: Any]]) throws -> [String: Any] {
        let config = LLMClient.Config(messages: [["role": "user", "content": parts]], model: "synthetic-vision",
                                      baseURL: Self.base, apiKey: "", streaming: false)
        let request = try OllamaChatAdapter.request(config)
        let body = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    func testInlineImagesTravelAsBase64NextToTheJoinedText() throws {
        let body = try self.request(parts: [
            ["type": "text", "text": "What is on the screen?"],
            ["type": "image_url", "image_url": ["url": "data:image/png;base64,U3ludGhldGlj"]],
            ["type": "text", "text": "Answer briefly."],
        ])
        let message = try XCTUnwrap((body["messages"] as? [[String: Any]])?.first)
        XCTAssertEqual(message["content"] as? String, "What is on the screen?\nAnswer briefly.")
        XCTAssertEqual(message["images"] as? [String], ["U3ludGhldGlj"])
    }

    func testAnUnknownContentPartIsRefusedBeforeAnyRequestIsBuilt() {
        for part in [["type": "audio", "audio": "synthetic"], ["text": "No type"]] as [[String: Any]] {
            XCTAssertThrowsError(try self.request(parts: [part])) { error in
                guard case let LLMError.invalidRequest(message) = error else { return XCTFail("Unexpected error \(error)") }
                XCTAssertEqual(message, AppLocalization.text("Invalid local model image."))
            }
        }
    }

    func testOnlyInlineBase64DataUrlsAreAccepted() {
        let refused: [String] = [
            "https://example.invalid/picture.png",
            "file:///tmp/picture.png",
            "data:image/png;base64,",
            "data:image/png,not-base64",
        ]
        for url in refused {
            XCTAssertThrowsError(try self.request(parts: [["type": "image_url", "image_url": ["url": url]]]), url) { error in
                guard case LLMError.invalidRequest = error else { return XCTFail("Unexpected error \(error) for \(url)") }
            }
        }
    }
}
