@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

final class PichiFeedbackDeliveryTests: XCTestCase {
    private var apiSubmission: FeedbackSubmission {
        FeedbackSubmission(email: "user@example.com", message: "Example", category: .issue, appDetails: nil)
    }

    private func isolatedSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FeedbackReceiptProtocol.self]
        return URLSession(configuration: configuration)
    }

    // MARK: - Delivery selection and brand validation

    func testDeliveryFollowsDistributionConfigurationAndEndpointWins() throws {
        var distribution = BrandDistribution.unconfigured
        XCTAssertEqual(FeedbackDelivery(distribution: distribution), .support)
        distribution.feedbackEmail = "team@example.com"
        XCTAssertEqual(FeedbackDelivery(distribution: distribution), .email("team@example.com"))
        distribution.feedbackEndpoint = "https://example.invalid/feedback"
        try distribution.validate()
        XCTAssertEqual(FeedbackDelivery(distribution: distribution), .endpoint(try XCTUnwrap(URL(string: "https://example.invalid/feedback"))))
    }

    func testDistributionRejectsRecipientsThatCouldAddHeadersOrAddresses() throws {
        var distribution = BrandDistribution.unconfigured
        for invalid in ["a@b.com,b@c.com", "Name <a@b.com>", "a@b.com\r\n", "a@b.com?bcc=c@d.com", "a@b", ".a@b.com", "a..b@b.com", ""] {
            distribution.feedbackEmail = invalid
            XCTAssertThrowsError(try distribution.validate(), invalid)
        }
        for valid in ["hello@pichi.ai", "first.last+tag@example.co.uk"] {
            distribution.feedbackEmail = valid
            XCTAssertNoThrow(try distribution.validate(), valid)
        }
        XCTAssertEqual(AppBrand.distribution.feedbackEmail, "hello@pichi.ai")
        XCTAssertEqual(FeedbackDelivery.configured, .email("hello@pichi.ai"))
    }

    func testDeliveryAcceptsOnlyWhatItCanHandle() {
        let noReplyAddress = FeedbackSubmission(email: "", message: "Example", category: .idea, appDetails: nil)
        let blank = FeedbackSubmission(email: "user@example.com", message: " \n ", category: .idea, appDetails: nil)
        let tooLong = FeedbackSubmission(email: "", message: String(repeating: "a", count: FeedbackSubmission.messageLimit + 1), category: .idea, appDetails: nil)
        let endpoint = FeedbackDelivery.endpoint(URL(string: "https://example.invalid/feedback")!)
        XCTAssertTrue(FeedbackDelivery.email("a@example.com").accepts(noReplyAddress))
        XCTAssertFalse(endpoint.accepts(noReplyAddress), "The HTTPS API still needs a reply address")
        XCTAssertTrue(endpoint.accepts(self.apiSubmission))
        for delivery in [FeedbackDelivery.email("a@example.com"), endpoint] {
            XCTAssertFalse(delivery.accepts(blank))
            XCTAssertFalse(delivery.accepts(tooLong))
        }
        XCTAssertFalse(FeedbackDelivery.support.accepts(self.apiSubmission))
    }

    func testBugReportURLComesFromPackageAndFallsBackToSupport() throws {
        let packaged = try BrandPackage.decode(Data(contentsOf: URL(fileURLWithPath: "Sources/Fluid/Branding/brand-package.json")))
        XCTAssertEqual(AppBrand.issueReportURL(for: packaged).absoluteString, "https://github.com/Pichi-AI/pichi-voice/issues/new?template=bug_report.yml")
        let website = "https://help.example.org"
        let profile = BrandProfile(appName: "Example", meetingName: "Meet", assistantName: "AI", tagline: "Example",
                                   accentLight: "#555555", accentDark: "#AAAAAA", website: website, support: website + "/contact")
        var package = BrandPackage(profile: profile)
        XCTAssertEqual(AppBrand.issueReportURL(for: package).absoluteString, website + "/contact")
        package.links = BrandLinks(issueReport: website + "/bugs/new")
        XCTAssertEqual(AppBrand.issueReportURL(for: package).absoluteString, website + "/bugs/new")
        for invalid in ["http://example.org/bugs", "https://user@example.org/bugs"] {
            package.links = BrandLinks(issueReport: invalid)
            XCTAssertThrowsError(try package.validate(), invalid)
        }
    }

    // MARK: - Mail draft composition

    @MainActor
    func testPackagedFormHandsUserDraftToMailWithoutPostingOrClaimingReceipt() async throws {
        let delivery = FeedbackDelivery.configured
        let session = self.isolatedSession()
        defer { session.invalidateAndCancel() }
        for details in [nil, "Test app and macOS versions"] as [String?] {
            let submission = FeedbackSubmission(email: "", message: "  Example report  ", category: .idea, appDetails: details)
            var drafts: [(String, String, String)] = []
            let outcome = try await delivery.submit(submission, session: session) { recipient, subject, body in
                drafts.append((recipient, subject, body))
                return true
            }
            XCTAssertEqual(outcome, .handedToMail)
            XCTAssertEqual(drafts.count, 1)
            XCTAssertEqual(drafts.first?.0, "hello@pichi.ai")
            XCTAssertEqual(drafts.first?.1, "\(AppBrand.appName): \(AppLocalization.text(FeedbackCategory.idea.rawValue))")
            XCTAssertEqual(drafts.first?.2, "Example report" + (details.map { "\n\n" + $0 } ?? ""))
        }
    }

    @MainActor
    func testSubjectNamesTheLocalizedCategory() async throws {
        for category in FeedbackCategory.allCases {
            var subject = ""
            _ = try await FeedbackDelivery.email("a@example.com").submit(
                FeedbackSubmission(email: "", message: "x", category: category, appDetails: nil)
            ) { _, composed, _ in subject = composed; return true }
            XCTAssertTrue(subject.hasSuffix(": " + AppLocalization.text(category.rawValue)), subject)
        }
    }

    // MARK: - Failure mapping

    @MainActor
    func testUnavailableMailAndBlankDraftDoNotReportDelivery() async {
        let delivery = FeedbackDelivery.email("support@example.com")
        do {
            _ = try await delivery.submit(self.apiSubmission) { _, _, _ in false }
            XCTFail("Unavailable mail must preserve an actionable failure")
        } catch {
            XCTAssertEqual(error as? FeedbackClient.Failure, .mailUnavailable)
        }
        let empty = FeedbackSubmission(email: "", message: "  ", category: .issue, appDetails: nil)
        do {
            _ = try await delivery.submit(empty) { _, _, _ in XCTFail("Empty draft composed"); return true }
            XCTFail("Empty draft accepted")
        } catch {
            XCTAssertEqual(error as? FeedbackClient.Failure, .invalid)
        }
    }

    @MainActor
    func testSupportOnlyDistributionNeverComposesOrPosts() async {
        do {
            _ = try await FeedbackDelivery.support.submit(self.apiSubmission) { _, _, _ in XCTFail("Nothing to compose"); return true }
            XCTFail("Support-only delivery accepted a draft")
        } catch {
            XCTAssertEqual(error as? FeedbackClient.Failure, .notConfigured)
        }
    }

    @MainActor
    func testEndpointDeliveryUsesReceiptWithoutOpeningMail() async throws {
        let endpoint = try XCTUnwrap(URL(string: "https://example.invalid/feedback"))
        let session = self.isolatedSession()
        defer { session.invalidateAndCancel() }
        let outcome = try await FeedbackDelivery.endpoint(endpoint).submit(self.apiSubmission, session: session) { _, _, _ in
            XCTFail("Configured API must use the existing HTTPS client")
            return false
        }
        XCTAssertEqual(outcome, .received)
    }

    // MARK: - Form flow (what the send button drives)

    @MainActor
    func testFormFlowMapsEveryOutcomeToWhatTheFormShows() async throws {
        let mail = FeedbackDelivery.email("hello@pichi.ai")
        let draft = FeedbackSubmission(email: "", message: "Example", category: .issue, appDetails: nil)
        var composed = 0
        let handed = await mail.perform(draft) { _, _, _ in composed += 1; return true }
        XCTAssertEqual(handed, .handedToMail, "A mail handoff must not show the received confirmation")
        XCTAssertEqual(composed, 1)
        let unavailable = await mail.perform(draft) { _, _, _ in false }
        XCTAssertEqual(unavailable, .failed(FeedbackClient.Failure.mailUnavailable.localizedDescription))
        let blank = await mail.perform(FeedbackSubmission(email: "", message: " ", category: .issue, appDetails: nil)) { _, _, _ in true }
        XCTAssertEqual(blank, .failed(FeedbackClient.Failure.invalid.localizedDescription))
        let support = await FeedbackDelivery.support.perform(draft) { _, _, _ in true }
        XCTAssertEqual(support, .failed(FeedbackClient.Failure.notConfigured.localizedDescription))

        let session = self.isolatedSession()
        defer { session.invalidateAndCancel() }
        let endpoint = FeedbackDelivery.endpoint(try XCTUnwrap(URL(string: "https://example.invalid/feedback")))
        let received = await endpoint.perform(self.apiSubmission, session: session) { _, _, _ in XCTFail("No mail for an API"); return true }
        XCTAssertEqual(received, .received)
    }

    @MainActor
    func testHistoryReportOpensConfiguredBugFormWithoutPreparingAnExample() {
        var opened: [URL] = []
        TranscriptionFeedbackReporter.presentReport(
            openExample: { XCTFail("No dictation text should be prepared for an unconfigured collector") },
            openIssuePage: { opened.append($0) }
        )
        XCTAssertEqual(opened, [AppBrand.issueReportURL])
    }

    // MARK: - Native control

    @MainActor
    func testPressingBugReportLinkOpensTheConfiguredIssueFormThroughTheSystemURLAction() async throws {
        var opened: [URL] = []
        let destination = try XCTUnwrap(URL(string: "https://example.invalid/bugs/new"))
        let view = FeedbackBugReportLink(destination: destination)
            .environment(\.openURL, OpenURLAction { url in
                opened.append(url)
                return .handled
            })
            .fixedSize()
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: host.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let point = NSPoint(x: host.frame.width / 2, y: host.frame.height / 2)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            window.sendEvent(event)
            await Task.yield()
        }
        XCTAssertEqual(opened, [destination])
        XCTAssertEqual(FeedbackBugReportLink().destination, AppBrand.issueReportURL)
    }
}

private final class FeedbackReceiptProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = self.request.url, url.absoluteString == "https://example.invalid/feedback",
              self.request.httpMethod == "POST",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            XCTFail("Unexpected request from feedback form")
            self.client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: Data(#"{"message":"Feedback submitted successfully"}"#.utf8))
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
