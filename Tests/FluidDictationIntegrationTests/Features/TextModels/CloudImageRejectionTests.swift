@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: a registered cloud provider's error reply stays hidden from every public error, so Command Mode
/// cannot read an image rejection in it. LLMClient recognizes the rejection in the raw reply first and
/// throws `ModelImageRejection`, which carries only the status and presents the hidden message.
/// Every request stays inside an intercepted session, including the GigaChat token exchange.
final class CloudImageRejectionTests: XCTestCase {
    func testImageRejectionInAHiddenCloudReplyIsRecognizedWithoutRevealingTheReply() async throws {
        for provider in CloudTextProvider.registered {
            for streaming in [false, true] {
                for status in [400, 415, 422] {
                    let context = CloudImageContext(provider: provider, reply: .imageRejection, status: status)
                    defer { context.cleanup() }
                    do {
                        _ = try await context.client.call(context.config(image: true, streaming: streaming))
                        XCTFail("An image rejection must fail the call")
                    } catch let rejection as ModelImageRejection {
                        XCTAssertEqual(rejection.status, status)
                        guard case let .httpError(outwardStatus, body)? = rejection.outwardError as? LLMError else {
                            XCTFail("The rejection must carry the hidden HTTP error")
                            continue
                        }
                        XCTAssertEqual(outwardStatus, status)
                        XCTAssertEqual(body, AppLocalization.text("Cloud provider request failed."))
                        XCTAssertEqual(rejection.localizedDescription, LLMError.httpError(status, body).localizedDescription)
                        for text in [body, rejection.localizedDescription, String(describing: rejection)] {
                            XCTAssertFalse(text.contains(CloudImageFixture.secretMarker), "Provider reply leaked: \(text)")
                            XCTAssertFalse(text.contains(CloudImageContext.apiKey), "Credential leaked: \(text)")
                        }
                    }
                    XCTAssertEqual(context.fixture.chatRequests, 1, "Command Mode, not LLMClient, retries without the image")
                    XCTAssertTrue(context.fixture.unexpectedRequests.isEmpty, "\(context.fixture.unexpectedRequests)")
                }
            }
        }
    }

    func testTheSameReplyToATextOnlyRequestStaysAPlainHiddenError() async {
        for provider in CloudTextProvider.registered {
            let context = CloudImageContext(provider: provider, reply: .imageRejection, status: 400)
            defer { context.cleanup() }
            await self.assertPlainHiddenError(context, config: context.config(image: false, streaming: false), status: 400)
        }
    }

    func testOtherFailuresOfAnImageRequestStayPlainHiddenErrors() async {
        let cases: [(reply: CloudImageFixture.Reply, status: Int)] = [
            (.unrelated, 400), (.imageRejection, 429), (.imageRejection, 500), (.oversizedImageRejection, 400),
        ]
        for provider in CloudTextProvider.registered {
            for entry in cases {
                let context = CloudImageContext(provider: provider, reply: entry.reply, status: entry.status)
                defer { context.cleanup() }
                await self.assertPlainHiddenError(context, config: context.config(image: true, streaming: false), status: entry.status)
            }
        }
    }

    func testOnlyRequestErrorsToRequestsThatSentAnImageCount() {
        let reply = #"{"error":{"message":"This model does not support image input"}}"#
        for status in [400, 415, 422] { XCTAssertTrue(ModelImageRejection.isRejection(status: status, rawReply: reply)) }
        for status in [401, 403, 404, 413, 429, 500, 503] { XCTAssertFalse(ModelImageRejection.isRejection(status: status, rawReply: reply)) }
        XCTAssertFalse(ModelImageRejection.isRejection(status: 400, rawReply: "Image exceeds the maximum allowed dimensions"))
        XCTAssertFalse(ModelImageRejection.isRejection(status: 400, rawReply: "Invalid model URI"))

        let text: [String: Any] = ["type": "text", "text": "Screen"]
        let image: [String: Any] = ["type": "image_url", "image_url": ["url": "data:image/png;base64,U3ludGhldGlj"]]
        let system: [String: Any] = ["role": "system", "content": "Synthetic system prompt."]
        let withImage: [[String: Any]] = [system, ["role": "user", "content": [text, image]]]
        XCTAssertTrue(ModelImageRejection.sendsImage(withImage))
        XCTAssertFalse(ModelImageRejection.sendsImage([system, ["role": "user", "content": "Screen"]]))
        XCTAssertFalse(ModelImageRejection.sendsImage([system, ["role": "user", "content": [text]]]))
        XCTAssertFalse(ModelImageRejection.sendsImage(nil))
    }

    private func assertPlainHiddenError(_ context: CloudImageContext, config: LLMClient.Config, status: Int,
                                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await context.client.call(config)
            XCTFail("The failure must reach the caller", file: file, line: line)
        } catch let LLMError.httpError(outwardStatus, body) {
            XCTAssertEqual(outwardStatus, status, file: file, line: line)
            XCTAssertEqual(body, AppLocalization.text("Cloud provider request failed."), file: file, line: line)
            XCTAssertFalse(body.contains(CloudImageFixture.secretMarker), file: file, line: line)
        } catch {
            XCTFail("Expected a plain hidden HTTP error, got \(error)", file: file, line: line)
        }
        XCTAssertEqual(context.fixture.chatRequests, 1, file: file, line: line)
        XCTAssertTrue(context.fixture.unexpectedRequests.isEmpty, "\(context.fixture.unexpectedRequests)", file: file, line: line)
    }
}

private final class CloudImageContext {
    static let apiKey = "synthetic-key-B27D"
    let fixture: CloudImageFixture
    let session: URLSession
    let client: LLMClient
    let provider: CloudTextProvider
    private let token = UUID().uuidString
    private let suite = "CloudImageRejection.\(UUID().uuidString)"

    init(provider: CloudTextProvider, reply: CloudImageFixture.Reply, status: Int) {
        self.provider = provider
        let fixture = CloudImageFixture(provider: provider, reply: reply, status: status)
        self.fixture = fixture
        CloudImageURLProtocol.register(fixture, token: self.token)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudImageURLProtocol.self]
        configuration.httpAdditionalHeaders = [CloudImageURLProtocol.tokenHeader: self.token]
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration)
        self.session = session
        // A private capability store: these calls send no temperature, and nothing is learned from them.
        self.client = LLMClient(session: session, temperatureSupport: ModelTemperatureSupport(
            defaults: UserDefaults(suiteName: self.suite) ?? UserDefaults()))
    }

    func config(image: Bool, streaming: Bool) -> LLMClient.Config {
        let model = self.provider.projectHeader == nil ? "synthetic-model" : "gpt://synthetic-folder/synthetic-model"
        let parts: [[String: Any]] = [
            ["type": "text", "text": "What is on the screen?"],
            ["type": "image_url", "image_url": ["url": "data:image/png;base64,U3ludGhldGlj"]],
        ]
        let message: [String: Any] = image
            ? ["role": "user", "content": parts]
            : ["role": "user", "content": "What is on the screen?"]
        var config = LLMClient.Config(messages: [message], model: model,
                                      baseURL: self.provider.baseURL, apiKey: Self.apiKey, streaming: streaming, maxTokens: 64)
        config.providerOptions = Dictionary(uniqueKeysWithValues: self.provider.fields.map {
            ($0.id, $0.defaultValue.isEmpty ? "synthetic-folder" : $0.defaultValue)
        })
        config.maxRetries = 1
        config.retryDelayMs = 0
        config.timeoutSeconds = 5
        return config
    }

    func cleanup() {
        self.session.invalidateAndCancel()
        CloudImageURLProtocol.unregister(token: self.token)
        UserDefaults(suiteName: self.suite)?.removePersistentDomain(forName: self.suite)
    }
}

private final class CloudImageFixture: @unchecked Sendable {
    enum Reply { case imageRejection, oversizedImageRejection, unrelated }
    // No word of the image rejection rule, so only the reply text decides the classification.
    static let secretMarker = "SyntheticReplyMustStayPrivate4F2A"
    let provider: CloudTextProvider
    let reply: Reply
    let status: Int
    private let lock = NSLock()
    private var chats = 0
    private var unexpected: [String] = []

    init(provider: CloudTextProvider, reply: Reply, status: Int) {
        self.provider = provider
        self.reply = reply
        self.status = status
    }

    var chatRequests: Int { self.lock.withLock { self.chats } }
    var unexpectedRequests: [String] { self.lock.withLock { self.unexpected } }
    func recordChat() { self.lock.withLock { self.chats += 1 } }
    func recordUnexpected(_ message: String) { self.lock.withLock { self.unexpected.append(message) } }

    var replyData: Data {
        let message = self.reply == .unrelated
            ? "Invalid model URI. " + Self.secretMarker
            : "This model does not support image input. " + Self.secretMarker + " " + CloudImageContext.apiKey
        var data = try! JSONSerialization.data(withJSONObject: ["error": ["type": "invalid_request_error", "message": message]])
        if self.reply == .oversizedImageRejection { data.append(Data(repeating: 0x20, count: 70 * 1024)) }
        return data
    }
}

/// Fully intercepted session fixture, including the descriptor's OAuth exchange.
/// A missing token or an unexpected route fails locally instead of reaching a server.
private final class CloudImageURLProtocol: URLProtocol {
    static let tokenHeader = "X-Cloud-Image-Fixture"
    private static let lock = NSLock()
    private nonisolated(unsafe) static var fixtures: [String: CloudImageFixture] = [:]
    static func register(_ fixture: CloudImageFixture, token: String) { self.lock.withLock { self.fixtures[token] = fixture } }
    static func unregister(token: String) { self.lock.withLock { _ = self.fixtures.removeValue(forKey: token) } }
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let token = self.request.value(forHTTPHeaderField: Self.tokenHeader),
              let fixture = Self.lock.withLock({ Self.fixtures[token] }), let url = self.request.url else {
            self.client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let status: Int
        let data: Data
        if case let .oauth(tokenURL) = fixture.provider.authorization, url == tokenURL {
            status = 200
            let token: [String: Any] = [
                "access_token": "synthetic-token-DD31", "expires_at": Date().addingTimeInterval(1800).timeIntervalSince1970 * 1000,
            ]
            data = try! JSONSerialization.data(withJSONObject: token)
        } else {
            guard let base = URL(string: fixture.provider.baseURL), url.host == base.host, url.path == "/v1/chat/completions" else {
                fixture.recordUnexpected("Unexpected request route")
                self.client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                return
            }
            fixture.recordChat()
            status = fixture.status
            data = fixture.replyData
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else {
            self.client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: data)
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
