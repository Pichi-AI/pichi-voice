@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the feedback page in a real window. It warns about a malformed reply address and about a
/// message near its limit, and the keyboard shortcut of its Send button posts the form to the service.
@MainActor
final class PichiFeedbackPageSubmissionTests: XCTestCase {
    private static let endpoint = URL(string: "https://example.invalid/feedback-page")!

    override func setUp() {
        super.setUp()
        PageSubmissionProtocol.reset()
    }

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PageSubmissionProtocol.self]
        return URLSession(configuration: configuration)
    }

    func testPageGuardsTheAddressAndTheMessageThenSendsFromTheKeyboard() async throws {
        let session = self.session()
        defer { session.invalidateAndCancel() }
        let model = FeedbackFormModel(delivery: .endpoint(Self.endpoint), session: session) { _, _, _ in
            XCTFail("An HTTPS service never opens a mail draft"); return true
        }
        model.email = "not an address"
        model.message = String(repeating: "a", count: FeedbackSubmission.messageLimit * 9 / 10)
        XCTAssertTrue(model.showsEmailField)
        XCTAssertFalse(model.canSend, "A malformed address blocks the service")

        let host = PichiMeetingUIHost(FeedbackView(model: model), size: NSSize(width: 700, height: 1000))
        defer { host.close() }
        await host.settle(timeout: 0.5)
        // The blocked form ignores the shortcut and posts nothing.
        host.keyEquivalent("\r", keyCode: 36)
        await host.settle(timeout: 0.3)
        XCTAssertEqual(PageSubmissionProtocol.requests.count, 0)
        XCTAssertFalse(model.sent)

        model.email = "user@example.com"
        XCTAssertTrue(model.canSend)
        await host.settle(timeout: 0.3)
        host.keyEquivalent("\r", keyCode: 36)
        let sent = await host.settle(timeout: 5) { model.sent }

        XCTAssertTrue(sent, "The shortcut submits the form")
        XCTAssertEqual(PageSubmissionProtocol.requests, ["POST \(Self.endpoint.absoluteString)"])
        XCTAssertEqual(model.message, "", "A delivered message is cleared")
        XCTAssertEqual(model.email, "")
    }

    func testSupportOnlyPageOffersNoForm() async {
        let model = FeedbackFormModel(delivery: .support, session: self.session()) { _, _, _ in true }
        let host = PichiMeetingUIHost(FeedbackView(model: model), size: NSSize(width: 700, height: 600))
        defer { host.close() }
        await host.settle(timeout: 0.5)
        host.keyEquivalent("\r", keyCode: 36)
        await host.settle(timeout: 0.3)
        XCTAssertFalse(model.sent)
        XCTAssertEqual(PageSubmissionProtocol.requests, [])
    }
}

private final class PageSubmissionProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: [String] = []
    static var requests: [String] { self.lock.withLock { self.seen } }
    static func reset() { self.lock.withLock { self.seen = [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = self.request.url!
        Self.lock.withLock { Self.seen.append("\(self.request.httpMethod ?? "") \(url.absoluteString)") }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: Data(#"{"message":"Feedback submitted successfully"}"#.utf8))
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
