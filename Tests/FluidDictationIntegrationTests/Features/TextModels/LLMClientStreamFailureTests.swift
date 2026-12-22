@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Failures that arrive after a successful HTTP status, and cancellation between
/// transport retries, must reach the caller instead of becoming an empty reply.
final class LLMClientStreamFailureTests: XCTestCase {
    override func tearDown() {
        StreamFailureURLProtocol.reset()
        super.tearDown()
    }

    func testErrorFrameAfterSuccessfulHeadersFailsTheCall() async throws {
        StreamFailureURLProtocol.configure(.payload(
            #"data: {"error":{"message":"Rate limit exceeded","code":429}}"# + "\n\ndata: [DONE]\n\n"))
        do {
            let response = try await self.client().call(self.config())
            XCTFail("An error frame returned a successful reply: \(response.content.debugDescription)")
        } catch let LLMError.httpError(code, message) {
            XCTAssertEqual(code, 429)
            XCTAssertTrue(message.contains("Rate limit exceeded"), message)
        }
    }

    func testErrorFrameAfterPartialContentDoesNotReturnTheFragment() async throws {
        StreamFailureURLProtocol.configure(.payload(
            #"data: {"choices":[{"index":0,"delta":{"content":"Partial"}}]}"# + "\n\n"
                + #"data: {"error":{"message":"Upstream overloaded"}}"# + "\n\ndata: [DONE]\n\n"))
        do {
            let response = try await self.client().call(self.config())
            XCTFail("A cut stream returned a successful reply: \(response.content.debugDescription)")
        } catch let LLMError.httpError(code, message) {
            XCTAssertEqual(code, 502, "A frame without a usable status reports a gateway failure")
            XCTAssertTrue(message.contains("Upstream overloaded"), message)
        }
    }

    func testErrorFrameThatAlsoCarriesChoicesDoesNotReturnTheFragment() async throws {
        // OpenRouter's documented mid-stream error: an error object beside a choice that finishes with "error".
        StreamFailureURLProtocol.configure(.payload(
            #"data: {"choices":[{"index":0,"delta":{"content":"Partial"}}]}"# + "\n\n"
                + #"data: {"error":{"code":"server_error","message":"Provider disconnected"},"#
                + #""choices":[{"index":0,"delta":{"content":""},"finish_reason":"error"}]}"# + "\n\ndata: [DONE]\n\n"))
        do {
            let response = try await self.client().call(self.config())
            XCTFail("An error frame with choices returned a successful reply: \(response.content.debugDescription)")
        } catch let LLMError.httpError(code, message) {
            XCTAssertEqual(code, 502, "A non-numeric code reports a gateway failure")
            XCTAssertTrue(message.contains("Provider disconnected"), message)
        }
    }

    func testNullErrorFieldBesideChoicesIsNotAFailure() async throws {
        StreamFailureURLProtocol.configure(.payload(
            #"data: {"error":null,"choices":[{"index":0,"delta":{"content":"Hello"}}]}"# + "\n\ndata: [DONE]\n\n"))
        let response = try await self.client().call(self.config())
        XCTAssertEqual(response.content, "Hello", "An explicit null error field beside choices carries no failure")
    }

    func testOrdinaryStreamWithoutErrorFrameIsUnchanged() async throws {
        StreamFailureURLProtocol.configure(.payload(
            #"data: {"choices":[{"index":0,"delta":{"content":"Hello"}}]}"# + "\n\n"
                + #"data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n"))
        let response = try await self.client().call(self.config())
        XCTAssertEqual(response.content, "Hello")
    }

    func testNullErrorFieldIsNotAFailure() async throws {
        StreamFailureURLProtocol.configure(.payload(
            #"data: {"error":null}"# + "\n\n"
                + #"data: {"choices":[{"index":0,"delta":{"content":"Hello"}}]}"# + "\n\ndata: [DONE]\n\n"))
        let response = try await self.client().call(self.config())
        XCTAssertEqual(response.content, "Hello", "An explicit null error field carries no failure")
    }

    func testFailureEventsOfAResponsesStreamDoNotReturnTheFragment() async throws {
        for failure in [
            #"{"type":"error","code":"rate_limit_exceeded","message":"Rate limit exceeded","param":null}"#,
            #"{"type":"response.failed","response":{"status":"failed","instructions":"Private prompt","error":{"code":"server_error","message":"Rate limit exceeded"}}}"#,
        ] {
            StreamFailureURLProtocol.configure(.payload(
                #"data: {"type":"response.output_text.delta","delta":"Partial"}"# + "\n\ndata: \(failure)\n\n"))
            do {
                let response = try await self.client().call(self.config(path: "/v1/responses"))
                XCTFail("A failed answer returned a successful reply: \(response.content.debugDescription)")
            } catch let LLMError.httpError(code, message) {
                XCTAssertEqual(code, 502, "An event without a usable status reports a gateway failure")
                XCTAssertTrue(message.contains("Rate limit exceeded"), message)
                XCTAssertFalse(message.contains("Private prompt"), "The message and the log keep the error, not the request")
            }
        }
    }

    func testCompletedResponsesStreamIsUnchanged() async throws {
        StreamFailureURLProtocol.configure(.payload(
            #"data: {"type":"response.created","response":{"status":"in_progress","error":null}}"# + "\n\n"
                + #"data: {"type":"response.output_text.delta","delta":"Hello"}"# + "\n\n"
                + #"data: {"type":"response.completed","response":{"status":"completed","error":null}}"# + "\n\n"))
        let response = try await self.client().call(self.config(path: "/v1/responses"))
        XCTAssertEqual(response.content, "Hello")
    }

    func testCancellationDuringRetryBackoffEndsTheCall() async throws {
        let firstRequest = expectation(description: "First attempt reached the transport")
        StreamFailureURLProtocol.configure(.failure(URLError(.networkConnectionLost)), onRequest: { count in
            if count == 1 { firstRequest.fulfill() }
        })
        var config = self.config()
        config.maxRetries = 3
        config.retryDelayMs = 60_000
        let client = self.client()
        let call = Task { try await client.call(config) }
        await fulfillment(of: [firstRequest], timeout: 5)
        call.cancel()
        do {
            _ = try await call.value
            XCTFail("A cancelled call returned a reply")
        } catch is CancellationError {
            // Expected: the back-off observes cancellation and ends the call.
        } catch {
            XCTFail("Cancellation during back-off surfaced as \(error)")
        }
        XCTAssertEqual(StreamFailureURLProtocol.requestCount, 1, "A cancelled call must not start another attempt")
    }

    // MARK: - Helpers

    private func client() -> LLMClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StreamFailureURLProtocol.self]
        return LLMClient(session: URLSession(configuration: configuration))
    }

    private func config(path: String = "/v1") -> LLMClient.Config {
        var config = LLMClient.Config(
            messages: [["role": "user", "content": "Clean up this dictation"]],
            model: "fixture-model",
            baseURL: "https://stream-failure.test\(path)",
            apiKey: "synthetic-key",
            streaming: true
        )
        config.maxRetries = 1
        config.timeoutSeconds = 5
        return config
    }
}

private final class StreamFailureURLProtocol: URLProtocol {
    enum Reply {
        case payload(String)
        case failure(URLError)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var reply = Reply.payload("")
    nonisolated(unsafe) private static var onRequest: (@Sendable (Int) -> Void)?
    nonisolated(unsafe) private static var requests = 0

    static var requestCount: Int { self.lock.withLock { self.requests } }

    static func configure(_ reply: Reply, onRequest: (@Sendable (Int) -> Void)? = nil) {
        self.lock.withLock {
            self.reply = reply
            self.onRequest = onRequest
            self.requests = 0
        }
    }

    static func reset() { self.configure(.payload("")) }

    override static func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "stream-failure.test"
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let (reply, onRequest, count) = Self.lock.withLock { () -> (Reply, (@Sendable (Int) -> Void)?, Int) in
            Self.requests += 1
            return (Self.reply, Self.onRequest, Self.requests)
        }
        defer { onRequest?(count) }
        switch reply {
        case let .failure(error):
            client?.urlProtocol(self, didFailWithError: error)
        case let .payload(payload):
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Content-Type": "text/event-stream"])
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(payload.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
