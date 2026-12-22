@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: a model that turns down an image does not end the command. Command Mode remembers the model as
/// text-only for its endpoint, tells the user in the chat that it cannot see the screen with it, and asks the
/// model again without the image. These tests drive the real Command Mode service in a synthetic profile
/// against an intercepted model endpoint. The reply of a registered cloud provider is hidden from Command Mode,
/// so that variant is covered at the client in `CloudImageRejectionTests`.
@MainActor
final class CommandImageRejectionRetryPichiTests: XCTestCase {
    func testAModelThatRejectsTheImageIsRememberedAsTextOnlyAndAskedAgainWithoutIt() async throws {
        let context = try RejectionContext(replies: [
            .failure(status: 400, message: "This model does not support image input"),
            .answer("Done: answered from your words."),
        ])
        defer { context.cleanup() }
        SettingsStore.shared.commandModeImageSharing = true
        let image = try await CommandImageAttachment.load(data: CommandImageSharingConsentTests.syntheticPNG())

        await context.service.processUserCommand("What is in this image?", image: image)
        try await context.waitUntilIdle(requests: 2)

        XCTAssertEqual(context.imageURLs(0), [image.dataURL], "The first request carries the allowed image")
        XCTAssertTrue(context.imageURLs(1).isEmpty, "The retry never sends the image again")
        XCTAssertEqual(ModelImageSupport.shared.isSupported(RejectionContext.model, baseURL: context.baseURL), false,
                       "The model is remembered as text-only for this endpoint")
        let notice = context.service.conversationHistory.first {
            $0.role == .assistant && $0.content.contains(RejectionContext.model)
        }
        XCTAssertNotNil(notice, "The chat says that this model cannot see the screen")
        XCTAssertEqual(context.service.conversationHistory.last?.content, "Done: answered from your words.")
    }

    func testAnUnrelatedFailureIsNotMistakenForAnImageRejection() async throws {
        let context = try RejectionContext(replies: [.failure(status: 400, message: "Invalid temperature")])
        defer { context.cleanup() }
        SettingsStore.shared.commandModeImageSharing = true
        let image = try await CommandImageAttachment.load(data: CommandImageSharingConsentTests.syntheticPNG())

        await context.service.processUserCommand("What is in this image?", image: image)
        try await context.waitUntilIdle(requests: 1)

        XCTAssertEqual(ModelImageSupport.shared.isSupported(RejectionContext.model, baseURL: context.baseURL), true,
                       "A request error that is not about images teaches nothing about image support")
        XCTAssertFalse(context.service.conversationHistory.contains {
            $0.role == .assistant && $0.content.contains(RejectionContext.model)
        })
    }
}

/// A synthetic account profile with one verified chat provider whose endpoint is intercepted, and a Command Mode
/// service bound to it. `cleanup` removes everything it wrote and selects the original profile again.
@MainActor
private final class RejectionContext {
    enum Reply {
        case failure(status: Int, message: String)
        case answer(String)
    }

    static let model = "synthetic-vision-rejects"
    let baseURL = "https://command-rejection.invalid/v1"
    let fixture = RejectionFixture()
    let service: CommandModeService
    private let originalProfile = PrivateProfileStorage.current
    private let profileDomain: String
    private let session: URLSession
    private let token = UUID().uuidString
    private let temperatureSuite = "CommandImageRejection.\(UUID().uuidString)"

    init(replies: [Reply]) throws {
        let id = UUID().uuidString
        let identity = AccountIdentity(issuer: "https://synthetic.invalid/command-image-rejection", subject: id, internalUserID: id)
        let profile = try PrivateProfileStorage.proposed(
            context: AccountContext(identity: identity, organizationID: "synthetic-org", workspaceID: "rejection", generation: UUID()),
            generation: UUID()
        )
        self.profileDomain = AppBrand.storageNamespace + ".private-profile." + profile.id
        let providerID = "command-rejection-\(UUID().uuidString)"
        let fingerprint = try XCTUnwrap(CloudTextProvider.connectionFingerprint(baseURL: self.baseURL, apiKey: "", options: [:]))
        // Nothing below throws, so `cleanup` always selects the original profile again.
        PrivateProfileStorage.select(profile)

        let settings = SettingsStore.shared
        settings.savedProviders = [SettingsStore.SavedProvider(id: providerID, name: "Synthetic", baseURL: self.baseURL, models: [Self.model])]
        settings.verifiedProviderFingerprints = [ModelRepository.shared.providerKey(for: providerID): fingerprint]
        settings.commandModeLinkedToGlobal = false
        settings.commandModeSelectedProviderID = providerID
        settings.commandModeSelectedModel = Self.model
        settings.enableAIStreaming = false
        ModelImageSupport.shared.record([Self.model: true], baseURL: self.baseURL)

        RejectionURLProtocol.register(self.fixture, token: self.token)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RejectionURLProtocol.self]
        configuration.httpAdditionalHeaders = [RejectionURLProtocol.tokenHeader: self.token]
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        self.session = URLSession(configuration: configuration)
        let client = LLMClient(session: self.session, temperatureSupport: ModelTemperatureSupport(
            defaults: UserDefaults(suiteName: self.temperatureSuite) ?? UserDefaults()))
        self.service = CommandModeService(llmClient: client)
        self.service.enableNotchOutput = false
        self.fixture.replies = replies.map { reply in
            switch reply {
            case let .failure(status, message):
                RejectionFixture.Scripted(status: status, data: Self.encode(["error": ["message": message]]))
            case let .answer(text):
                RejectionFixture.Scripted(status: 200, data: Self.encode([
                    "id": "synthetic", "object": "chat.completion",
                    "choices": [["index": 0, "message": ["role": "assistant", "content": text], "finish_reason": "stop"]],
                ]))
            }
        }
    }

    func imageURLs(_ request: Int) -> [String] {
        let requests = self.fixture.requests
        guard requests.indices.contains(request) else { return [] }
        let messages = requests[request]["messages"] as? [[String: Any]] ?? []
        return messages.flatMap { $0["content"] as? [[String: Any]] ?? [] }
            .filter { $0["type"] as? String == "image_url" }
            .map { ($0["image_url"] as? [String: Any])?["url"] as? String ?? "" }
    }

    func waitUntilIdle(requests: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, self.fixture.requests.count < requests || self.service.isProcessing {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(self.fixture.requests.count, requests, file: file, line: line)
        XCTAssertFalse(self.service.isProcessing, file: file, line: line)
        XCTAssertTrue(self.fixture.unexpected.isEmpty, "\(self.fixture.unexpected)", file: file, line: line)
    }

    func cleanup() {
        self.session.invalidateAndCancel()
        RejectionURLProtocol.unregister(token: self.token)
        PrivateProfileStorage.select(self.originalProfile)
        UserDefaults.standard.removePersistentDomain(forName: self.profileDomain)
        UserDefaults.standard.removePersistentDomain(forName: self.temperatureSuite)
    }

    private static func encode(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }
}

/// Records each chat request and answers it with the next scripted reply.
private final class RejectionFixture: @unchecked Sendable {
    struct Scripted {
        let status: Int
        let data: Data
    }

    private let lock = NSLock()
    private var bodies: [[String: Any]] = []
    private var scripted: [Scripted] = []
    private var unexpectedRequests: [String] = []

    var replies: [Scripted] {
        get { self.lock.withLock { self.scripted } }
        set { self.lock.withLock { self.scripted = newValue } }
    }

    var requests: [[String: Any]] { self.lock.withLock { self.bodies } }
    var unexpected: [String] { self.lock.withLock { self.unexpectedRequests } }

    func reply(to body: Data, path: String) -> Scripted? {
        self.lock.withLock {
            guard path.hasSuffix("/chat/completions"),
                  let request = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            else {
                self.unexpectedRequests.append(path)
                return nil
            }
            self.bodies.append(request)
            guard !self.scripted.isEmpty else {
                self.unexpectedRequests.append("No reply left for request \(self.bodies.count)")
                return nil
            }
            return self.scripted.removeFirst()
        }
    }
}

/// The intercepted model endpoint: a request without the fixture's token or to another route fails locally.
private final class RejectionURLProtocol: URLProtocol {
    static let tokenHeader = "X-Command-Image-Rejection-Fixture"
    private static let lock = NSLock()
    private nonisolated(unsafe) static var fixtures: [String: RejectionFixture] = [:]

    static func register(_ fixture: RejectionFixture, token: String) {
        self.lock.withLock { self.fixtures[token] = fixture }
    }

    static func unregister(token: String) {
        self.lock.withLock { _ = self.fixtures.removeValue(forKey: token) }
    }

    override static func canInit(with _: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let token = self.request.value(forHTTPHeaderField: Self.tokenHeader),
              let fixture = Self.lock.withLock({ Self.fixtures[token] }),
              let url = self.request.url,
              let reply = fixture.reply(to: Self.body(of: self.request), path: url.path),
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"])
        else {
            self.client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: reply.data)
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
