@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: images of the user's screen leave the device only after the profile allowed it. These tests drive the
/// real Command Mode service in a synthetic profile against an intercepted model endpoint. The model asks for a
/// screenshot, the consent card is answered with synthetic clicks, and the next request is checked for the image.
/// The screenshot is a synthetic PNG that the model's command copies into the chat's capture folder.
@MainActor
final class CommandImageConsentFlowTests: XCTestCase {
    private final class ClickWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    private final class ClickHostingView: NSHostingView<AnyView> {
        override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
    }

    private final class Recorder {
        var frames: [CommandImageConsentCard.Answer: CGRect] = [:]
    }

    private static let withImages = "## SEEING THE USER'S SCREEN"
    private static let declined = "hasn't allowed Command Mode to send screenshots or images"
    private var eventNumber = 0

    func testAllowingSendsTheFirstScreenshotAndLaterOnesWithoutAsking() async throws {
        let context = try ConsentFlowContext(replies: [.screenshot, .screenshot, .answer("Done: I can see the synthetic image.")])
        defer { context.cleanup() }
        SettingsStore.shared.commandModeConfirmBeforeExecute = false
        XCTAssertNil(SettingsStore.shared.commandModeImageSharing, "a new profile has not been asked")

        await context.service.processUserCommand("What is on my screen?")
        let pending = try XCTUnwrap(context.service.pendingCommand, "the screenshot waits for consent although commands run without asking")
        XCTAssertEqual(pending.imagePath, context.capture.path)
        XCTAssertEqual(context.fixture.requests.count, 1)
        XCTAssertTrue(context.systemPrompt(0).contains(Self.withImages))
        XCTAssertFalse(context.captureExists, "nothing ran before the answer")

        try await self.answer(.allow, for: pending, in: context)
        try await context.waitUntilIdle(requests: 3)

        XCTAssertEqual(SettingsStore.shared.commandModeImageSharing, true)
        XCTAssertEqual(context.storedAnswer, true, "the answer is kept in the profile")
        XCTAssertEqual(context.imageURLs(1).count, 1, "the allowed screenshot goes with the next request")
        XCTAssertTrue(context.imageURLs(1).first?.hasPrefix("data:image/jpeg;base64,") == true)
        XCTAssertEqual(context.imageURLs(2).count, 1, "a later screenshot is sent without asking again")
        XCTAssertNil(context.service.pendingCommand)
        XCTAssertFalse(context.captureExists, "each capture is removed right after it has been read")
        let notes = context.toolResults.map { $0["image"] as? String ?? "" }
        XCTAssertEqual(notes, Array(repeating: "Attached \(context.capture.path) (4x3) in the next message.", count: 2))
        XCTAssertEqual(context.service.conversationHistory.last?.content, "Done: I can see the synthetic image.")
    }

    func testRunningWithoutImagesRunsTheCommandAndSendsOnlyItsText() async throws {
        let context = try ConsentFlowContext(replies: [.screenshot, .answer("Done: tell me what you see.")])
        defer { context.cleanup() }
        SettingsStore.shared.commandModeConfirmBeforeExecute = true

        await context.service.processUserCommand("What is on my screen?")
        let pending = try XCTUnwrap(context.service.pendingCommand)
        try await self.answer(.runWithoutImages, for: pending, in: context)
        try await context.waitUntilIdle(requests: 2)

        XCTAssertEqual(SettingsStore.shared.commandModeImageSharing, false)
        XCTAssertEqual(context.storedAnswer, false)
        XCTAssertTrue(context.imageURLs(1).isEmpty, "a declined screenshot is never sent")
        let result = try XCTUnwrap(context.toolResults.first)
        XCTAssertEqual(result["success"] as? Bool, true, "the command still ran")
        XCTAssertEqual(result["image"] as? String, CommandImageCaptures.Refusal.sharingOff.errorDescription)
        XCTAssertFalse(context.captureExists, "the unsent capture is removed too")
        XCTAssertFalse(context.service.awaitsImageConsent(for: context.capture.path), "the profile is not asked again")
        XCTAssertFalse(context.systemPrompt(1).contains(Self.withImages), "the model is no longer asked to look")
        XCTAssertTrue(context.systemPrompt(1).contains(Self.declined))
        XCTAssertEqual(context.service.conversationHistory.last?.content, "Done: tell me what you see.")
    }

    func testCancellingRunsNothingAndAsksAgainNextTime() async throws {
        let context = try ConsentFlowContext(replies: [.screenshot])
        defer { context.cleanup() }

        await context.service.processUserCommand("What is on my screen?")
        let pending = try XCTUnwrap(context.service.pendingCommand)
        try await self.answer(.cancel, for: pending, in: context)
        try await context.waitUntilIdle(requests: 1)

        XCTAssertNil(context.service.pendingCommand)
        XCTAssertNil(SettingsStore.shared.commandModeImageSharing, "cancelling is not an answer")
        XCTAssertTrue(context.service.awaitsImageConsent(for: context.capture.path))
        XCTAssertFalse(context.captureExists, "the command never ran")
        XCTAssertEqual(context.service.conversationHistory.last?.content, AppLocalization.text("Command cancelled."))
    }

    func testAPathOutsideTheCaptureFolderIsRefusedWithoutAsking() async throws {
        let context = try ConsentFlowContext(replies: [.outsideImage, .answer("Done: copy it into the capture folder first.")])
        defer { context.cleanup() }
        SettingsStore.shared.commandModeConfirmBeforeExecute = true

        await context.service.processUserCommand("What is in this picture?")
        try await context.waitUntilIdle(requests: 2)

        XCTAssertNil(SettingsStore.shared.commandModeImageSharing, "nothing was asked")
        XCTAssertTrue(context.imageURLs(1).isEmpty)
        let refusal = CommandImageCaptures.Refusal.outsideFolder(
            path: context.picture.path, folder: CommandScreenshots.root.standardizedFileURL.path
        )
        XCTAssertEqual(context.toolResults.first?["image"] as? String, refusal.errorDescription)
        XCTAssertTrue(FileManager.default.fileExists(atPath: context.picture.path), "a file outside the folder is never removed")
    }

    /// A summary on this Mac refuses commands. The composer was cleared before the refusal, so the words were lost.
    func testACommandTypedDuringAMeetingSummaryStaysInTheComposer() async throws {
        let context = try ConsentFlowContext(replies: [.answer("Done: sent after the summary.")])
        defer { context.cleanup() }
        let asr = AppServices.shared.asr
        asr.showError = false
        defer { asr.showError = false }
        let host = PichiMeetingUIHost(
            CommandModeView(service: context.service, isActive: true).environmentObject(AppServices.shared),
            size: NSSize(width: 980, height: 680)
        )
        defer { host.close() }
        await host.settle(timeout: 0.5)
        let composer = try XCTUnwrap(host.descendants(NSTextField.self).filter(\.isEditable).first { field in
            host.window.makeFirstResponder(field) && (field.currentEditor() as? NSTextView).map(DictationTextTarget.accepts) == true
        }, host.dump())
        try host.type("List my downloads", into: composer)
        await host.settle(timeout: 0.3)

        try await MeetingSummaryActivityCoordinator.shared.withSummary {
            host.pressReturn()
            let explained = await host.settle(timeout: 2) { asr.showError }
            XCTAssertTrue(explained, "The person is told to wait for the summary\n\(host.dump())")
            await host.settle(timeout: 0.3)
            XCTAssertEqual(composer.stringValue, "List my downloads")
            XCTAssertTrue(context.fixture.requests.isEmpty)
        }

        XCTAssertTrue(host.window.makeFirstResponder(composer))
        host.pressReturn()
        try await context.waitUntilIdle(requests: 1)
        let cleared = await host.settle(timeout: 2) { composer.stringValue.isEmpty }
        XCTAssertTrue(cleared, "A command that was sent leaves the composer\n\(host.dump())")
    }

    func testAnAttachedImageIsSentOnlyWithTheProfilesConsent() async throws {
        let context = try ConsentFlowContext(replies: [.answer("Done: answered from your words."), .answer("Done: I see it.")])
        defer { context.cleanup() }
        let image = try await CommandImageAttachment.load(data: CommandImageSharingConsentTests.syntheticPNG())

        SettingsStore.shared.commandModeImageSharing = false
        await context.service.processUserCommand("What is in this image?", image: image)
        try await context.waitUntilIdle(requests: 1)
        XCTAssertTrue(context.imageURLs(0).isEmpty, "turning sending off also holds back an image the user attached")
        XCTAssertTrue(context.systemPrompt(0).contains(Self.declined))

        SettingsStore.shared.commandModeImageSharing = true
        await context.service.processUserCommand("And now?", image: image)
        try await context.waitUntilIdle(requests: 2)
        XCTAssertEqual(context.imageURLs(1), [image.dataURL])
        XCTAssertTrue(context.systemPrompt(1).contains(Self.withImages))
    }

    // MARK: - Clicking the card

    /// Shows the consent where Command Mode shows its command review, then clicks one answer.
    private func answer(_ answer: CommandImageConsentCard.Answer, for pending: CommandModeService.PendingCommand,
                        in context: ConsentFlowContext) async throws {
        let recorder = Recorder()
        let review = Text("Review command")
            .commandImageConsent(pending, service: context.service) { recorder.frames[$0] = $1 }
        let size = NSSize(width: 720, height: 420)
        let host = ClickHostingView(rootView: AnyView(review
                .frame(width: size.width, height: size.height)
                .coordinateSpace(name: CommandImageConsentCard.layoutSpace)
                .appTheme(.light)))
        host.frame = NSRect(origin: .zero, size: size)
        let window = ClickWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        let deadline = Date().addingTimeInterval(2)
        while recorder.frames.count < CommandImageConsentCard.Answer.allCases.count, Date() < deadline {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        try self.click(XCTUnwrap(recorder.frames[answer], "the card offers every answer"), in: window, host: host)
        // The card answers in a task; wait until the service took the command or dropped it.
        let answered = Date().addingTimeInterval(5)
        while context.service.pendingCommand?.id == pending.id, Date() < answered {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotEqual(context.service.pendingCommand?.id, pending.id, "the click reached the card")
    }

    private func click(_ frame: CGRect, in window: NSWindow, host: NSView) throws {
        let point = host.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        for (offset, type) in [NSEvent.EventType.leftMouseDown, .leftMouseUp].enumerated() {
            self.eventNumber += 1
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: timestamp + Double(offset) * 0.05,
                windowNumber: window.windowNumber, context: nil, eventNumber: self.eventNumber, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            )))
            // Let SwiftUI's gesture recognizer observe the press before the release.
            for _ in 0..<5 { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        }
    }
}

/// A synthetic account profile with one verified chat provider whose endpoint is intercepted, and a Command Mode
/// service bound to it. Everything it writes goes to the profile's defaults, a private folder or the chat's
/// capture folder; `cleanup` removes them and selects the original profile again.
@MainActor
private final class ConsentFlowContext {
    enum Reply {
        case screenshot
        case outsideImage
        case answer(String)
    }

    static let model = "synthetic-vision"
    let fixture = ConsentFlowFixture()
    let service: CommandModeService
    let capture: URL
    let picture: URL
    private let originalProfile = PrivateProfileStorage.current
    private let profileDomain: String
    private let scratch: URL
    private let session: URLSession
    private let token = UUID().uuidString
    private let temperatureSuite = "CommandImageConsentFlow.\(UUID().uuidString)"

    init(replies: [Reply]) throws {
        let manager = FileManager.default
        self.scratch = manager.temporaryDirectory.appendingPathComponent("CommandImageConsentFlow-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: self.scratch, withIntermediateDirectories: true)
        self.picture = self.scratch.appendingPathComponent("picture.png")
        try CommandImageSharingConsentTests.syntheticPNG().write(to: self.picture)

        let id = UUID().uuidString
        let identity = AccountIdentity(issuer: "https://synthetic.invalid/command-image-consent", subject: id, internalUserID: id)
        let profile = try PrivateProfileStorage.proposed(
            context: AccountContext(identity: identity, organizationID: "synthetic-org", workspaceID: "consent", generation: UUID()),
            generation: UUID()
        )
        self.profileDomain = AppBrand.storageNamespace + ".private-profile." + profile.id
        let providerID = "command-consent-\(UUID().uuidString)"
        let baseURL = "https://command-consent.invalid/v1"
        let fingerprint = try XCTUnwrap(CloudTextProvider.connectionFingerprint(baseURL: baseURL, apiKey: "", options: [:]))
        // Nothing below throws, so `cleanup` always selects the original profile again.
        PrivateProfileStorage.select(profile)

        let settings = SettingsStore.shared
        settings.savedProviders = [SettingsStore.SavedProvider(id: providerID, name: "Synthetic", baseURL: baseURL, models: [Self.model])]
        settings.verifiedProviderFingerprints = [ModelRepository.shared.providerKey(for: providerID): fingerprint]
        settings.commandModeLinkedToGlobal = false
        settings.commandModeSelectedProviderID = providerID
        settings.commandModeSelectedModel = Self.model
        settings.enableAIStreaming = false
        ModelImageSupport.shared.record([Self.model: true], baseURL: baseURL)

        ConsentFlowURLProtocol.register(self.fixture, token: self.token)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ConsentFlowURLProtocol.self]
        configuration.httpAdditionalHeaders = [ConsentFlowURLProtocol.tokenHeader: self.token]
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        self.session = URLSession(configuration: configuration)
        let client = LLMClient(session: self.session, temperatureSupport: ModelTemperatureSupport(
            defaults: UserDefaults(suiteName: self.temperatureSuite) ?? UserDefaults()))
        self.service = CommandModeService(llmClient: client)
        self.service.enableNotchOutput = false
        self.capture = URL(fileURLWithPath: CommandScreenshots.screenPath(forChat: self.service.currentChatID ?? "unsaved"))

        let capture = self.capture.path
        let picture = self.picture.path
        self.fixture.replies = replies.map { reply in
            switch reply {
            case .screenshot:
                Self.toolCall(command: "cp '\(picture)' '\(capture)'", imagePath: capture)
            case .outsideImage:
                Self.toolCall(command: "ls '\(picture)'", imagePath: picture)
            case let .answer(text):
                Self.reply(["role": "assistant", "content": text])
            }
        }
    }

    var captureExists: Bool { FileManager.default.fileExists(atPath: self.capture.path) }

    var storedAnswer: Bool? {
        UserDefaults(suiteName: self.profileDomain)?.object(forKey: SettingsStore.Keys.commandModeImageSharing) as? Bool
    }

    /// The command results the service sent back to the model.
    var toolResults: [[String: Any]] {
        self.service.conversationHistory.filter { $0.role == .tool }.compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.content.utf8)) as? [String: Any]
        }
    }

    func systemPrompt(_ request: Int) -> String {
        self.messages(request).first { $0["role"] as? String == "system" }?["content"] as? String ?? ""
    }

    func imageURLs(_ request: Int) -> [String] {
        self.messages(request).flatMap { $0["content"] as? [[String: Any]] ?? [] }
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
        ConsentFlowURLProtocol.unregister(token: self.token)
        try? FileManager.default.removeItem(at: self.capture.deletingLastPathComponent())
        PrivateProfileStorage.select(self.originalProfile)
        UserDefaults.standard.removePersistentDomain(forName: self.profileDomain)
        UserDefaults.standard.removePersistentDomain(forName: self.temperatureSuite)
        try? FileManager.default.removeItem(at: self.scratch)
    }

    private func messages(_ request: Int) -> [[String: Any]] {
        let requests = self.fixture.requests
        guard requests.indices.contains(request) else { return [] }
        return requests[request]["messages"] as? [[String: Any]] ?? []
    }

    private static func toolCall(command: String, imagePath: String) -> Data {
        let arguments: [String: Any] = ["command": command, "purpose": "Looking at your screen", "imagePath": imagePath]
        let encoded = (try? JSONSerialization.data(withJSONObject: arguments)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return self.reply([
            "role": "assistant",
            "content": "",
            "tool_calls": [[
                "id": "call_\(UUID().uuidString.prefix(8))",
                "type": "function",
                "function": ["name": "execute_terminal_command", "arguments": encoded],
            ]],
        ])
    }

    private static func reply(_ message: [String: Any]) -> Data {
        let body: [String: Any] = ["id": "synthetic", "object": "chat.completion",
                                   "choices": [["index": 0, "message": message, "finish_reason": "stop"]]]
        return (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
    }
}

/// Records each chat request and answers it with the next scripted reply.
private final class ConsentFlowFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [[String: Any]] = []
    private var scripted: [Data] = []
    private var unexpectedRequests: [String] = []

    var replies: [Data] {
        get { self.lock.withLock { self.scripted } }
        set { self.lock.withLock { self.scripted = newValue } }
    }

    var requests: [[String: Any]] { self.lock.withLock { self.bodies } }
    var unexpected: [String] { self.lock.withLock { self.unexpectedRequests } }

    func reply(to body: Data, path: String) -> Data? {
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
private final class ConsentFlowURLProtocol: URLProtocol {
    static let tokenHeader = "X-Command-Image-Consent-Fixture"
    private static let lock = NSLock()
    private nonisolated(unsafe) static var fixtures: [String: ConsentFlowFixture] = [:]

    static func register(_ fixture: ConsentFlowFixture, token: String) {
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
              let data = fixture.reply(to: Self.body(of: self.request), path: url.path),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"])
        else {
            self.client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: data)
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
