@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

@MainActor
final class PichiFeedbackDeliveryTests: XCTestCase {
    private var apiSubmission: FeedbackSubmission {
        FeedbackSubmission(email: "user@example.com", message: "Example", category: .issue, appDetails: nil)
    }

    private let analytics = AnalyticsConfig(postHogApiKey: "phc_feedback_fixture", postHogHost: "https://synthetic.invalid")
    private let noAnalytics = AnalyticsConfig.from(info: [:])

    private func isolatedSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FeedbackReceiptProtocol.self]
        return URLSession(configuration: configuration)
    }

    // MARK: - Delivery selection and brand validation

    func testDeliveryFollowsDistributionConfigurationAndEndpointWins() throws {
        var distribution = BrandDistribution.unconfigured
        XCTAssertEqual(FeedbackDelivery(distribution: distribution, analytics: self.noAnalytics), .support)
        XCTAssertEqual(FeedbackDelivery(distribution: distribution, analytics: self.analytics), .analytics(self.analytics))
        distribution.feedbackEmail = "team@example.com"
        XCTAssertEqual(FeedbackDelivery(distribution: distribution, analytics: self.noAnalytics), .email("team@example.com"))
        XCTAssertEqual(FeedbackDelivery(distribution: distribution, analytics: self.analytics), .analytics(self.analytics),
                       "A build with analytics sends feedback without a mail app")
        distribution.feedbackEndpoint = "https://example.invalid/feedback"
        try distribution.validate()
        XCTAssertEqual(FeedbackDelivery(distribution: distribution, analytics: self.analytics),
                       .endpoint(try XCTUnwrap(URL(string: "https://example.invalid/feedback"))))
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
        XCTAssertEqual(FeedbackDelivery(distribution: AppBrand.distribution, analytics: self.noAnalytics),
                       .email("hello@pichi.ai"))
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
        XCTAssertTrue(FeedbackDelivery.analytics(self.analytics).accepts(noReplyAddress), "PostHog needs no reply address")
        XCTAssertFalse(FeedbackDelivery.analytics(self.analytics).accepts(blank))
        XCTAssertFalse(FeedbackDelivery.support.accepts(self.apiSubmission))
    }

    func testBugReportURLComesFromPackageAndFallsBackToSupport() {
        let packaged = AppBrand.packagedPackage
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

    func testPackagedFormHandsUserDraftToMailWithoutPostingOrClaimingReceipt() async throws {
        let delivery = FeedbackDelivery(distribution: AppBrand.distribution, analytics: self.noAnalytics)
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
            XCTAssertEqual(FeedbackDelivery.subject(for: .idea, language: .english), "\(AppBrand.appName): Suggest an idea")
            XCTAssertEqual(drafts.first?.2, "Example report" + (details.map { "\n\n" + $0 } ?? ""))
        }
    }

    func testSubjectNamesTheCategoryInTheInterfaceLanguage() async throws {
        let app = AppBrand.appName
        XCTAssertEqual(FeedbackDelivery.subject(for: .idea, language: .russian), "\(app): Предложить идею")
        XCTAssertEqual(FeedbackDelivery.subject(for: .idea, language: .english), "\(app): Suggest an idea")
        for (language, expected) in [(PichiInterfaceLanguage.russian, "\(app): Предложить идею"), (.english, "\(app): Suggest an idea")] {
            var subject = ""
            _ = try await FeedbackDelivery.email("a@example.com").submit(
                FeedbackSubmission(email: "", message: "x", category: .idea, appDetails: nil), language: language
            ) { _, composed, _ in subject = composed; return true }
            XCTAssertEqual(subject, expected)
        }
    }

    func testMailtoFallbackEncodesRecipientSubjectAndBody() throws {
        let url = try XCTUnwrap(FeedbackDelivery.mailtoURL(recipient: "hello@pichi.ai", subject: "App: Идея", body: "a&b=c\n\nline #2"))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "mailto")
        XCTAssertEqual(components.path, "hello@pichi.ai")
        XCTAssertEqual(components.queryItems?.first { $0.name == "subject" }?.value, "App: Идея")
        XCTAssertEqual(components.queryItems?.first { $0.name == "body" }?.value, "a&b=c\n\nline #2")
    }

    // MARK: - Mail handoff routes

    /// Records what the handoff asked AppKit to do.
    private final class MailRouteProbe {
        var composed: [(recipient: String, subject: String, body: String)] = []
        var checked: [URL] = []
        var opened: [URL] = []
    }

    private func routes(_ probe: MailRouteProbe, composes: Bool, handlerExists: Bool, opens: Bool) -> FeedbackDelivery.MailRoutes {
        FeedbackDelivery.MailRoutes(
            compose: { recipient, subject, body in
                probe.composed.append((recipient, subject, body))
                return composes
            },
            canOpen: { probe.checked.append($0); return handlerExists },
            open: { probe.opened.append($0); return opens }
        )
    }

    /// Hands the draft "App: Идея" / "a&b" to hello@pichi.ai through the probed routes.
    private func handoff(_ probe: MailRouteProbe, composes: Bool, handlerExists: Bool, opens: Bool) -> Bool {
        let routes = self.routes(probe, composes: composes, handlerExists: handlerExists, opens: opens)
        return FeedbackDelivery.openMailDraft(recipient: "hello@pichi.ai", subject: "App: Идея", body: "a&b", routes: routes)
    }

    func testMailHandoffPrefersTheComposeServiceAndOpensNoURL() {
        let probe = MailRouteProbe()
        XCTAssertTrue(self.handoff(probe, composes: true, handlerExists: true, opens: true))
        XCTAssertEqual(probe.composed.map { $0.recipient }, ["hello@pichi.ai"])
        XCTAssertEqual(probe.composed.map { $0.subject }, ["App: Идея"])
        XCTAssertEqual(probe.composed.map { $0.body }, ["a&b"])
        XCTAssertTrue(probe.checked.isEmpty)
        XCTAssertTrue(probe.opened.isEmpty)
    }

    func testMailHandoffFallsBackToTheDefaultMailtoHandler() throws {
        let probe = MailRouteProbe()
        XCTAssertTrue(self.handoff(probe, composes: false, handlerExists: true, opens: true))
        let expected = try XCTUnwrap(FeedbackDelivery.mailtoURL(recipient: "hello@pichi.ai", subject: "App: Идея", body: "a&b"))
        XCTAssertEqual(probe.composed.count, 1)
        XCTAssertEqual(probe.checked, [expected])
        XCTAssertEqual(probe.opened, [expected])
    }

    func testMailHandoffFailsWithoutAHandlerOrWhenOpeningFails() {
        let missing = MailRouteProbe()
        XCTAssertFalse(self.handoff(missing, composes: false, handlerExists: false, opens: true))
        XCTAssertEqual(missing.checked.count, 1)
        XCTAssertTrue(missing.opened.isEmpty, "No mailto URL is opened without a registered handler")

        let refused = MailRouteProbe()
        XCTAssertFalse(self.handoff(refused, composes: false, handlerExists: true, opens: false))
        XCTAssertEqual(refused.opened.count, 1)
    }

    /// A sharing service that records the draft instead of opening Mail.
    private final class RecordingSharingService: NSSharingService {
        var accepts = true
        var performedItems: [[Any]] = []

        init() {
            super.init(title: "Test mail", image: NSImage(), alternateImage: nil) {}
        }

        override func canPerform(withItems items: [Any]?) -> Bool { self.accepts }
        override func perform(withItems items: [Any]) { self.performedItems.append(items) }
    }

    func testSharingRouteAddressesTheDraftThroughTheService() {
        let service = RecordingSharingService()
        let routes = FeedbackDelivery.MailRoutes.sharing(through: { service })
        XCTAssertTrue(routes.compose("hello@pichi.ai", "App: Идея", "a&b"))
        XCTAssertEqual(service.recipients, ["hello@pichi.ai"])
        XCTAssertEqual(service.subject, "App: Идея")
        XCTAssertEqual(service.performedItems.count, 1)
        XCTAssertEqual(service.performedItems.first?.compactMap { $0 as? String }, ["a&b"])
    }

    func testSharingRouteLeavesTheDraftToTheFallbackWhenNoServiceCanTakeIt() {
        XCTAssertFalse(FeedbackDelivery.MailRoutes.sharing(through: { nil }).compose("hello@pichi.ai", "App: Идея", "a&b"))
        let refusing = RecordingSharingService()
        refusing.accepts = false
        XCTAssertFalse(FeedbackDelivery.MailRoutes.sharing(through: { refusing }).compose("hello@pichi.ai", "App: Идея", "a&b"))
        XCTAssertTrue(refusing.performedItems.isEmpty, "A service that cannot take the draft is never performed")
        XCTAssertNil(refusing.recipients)
    }

    func testFormShowsTheMailErrorWhenNeitherRouteCanTakeTheDraft() async {
        let probe = MailRouteProbe()
        let routes = self.routes(probe, composes: false, handlerExists: false, opens: false)
        let model = FeedbackFormModel(delivery: .email("hello@pichi.ai"), session: self.isolatedSession(), composeEmail: { recipient, subject, body in
            FeedbackDelivery.openMailDraft(recipient: recipient, subject: subject, body: body, routes: routes)
        })
        model.message = "Draft"
        await model.submit()
        XCTAssertEqual(model.error, FeedbackDelivery.Failure.mailUnavailable.errorDescription)
        XCTAssertEqual(model.message, "Draft")
        XCTAssertFalse(model.sent)
        XCTAssertEqual(probe.composed.count, 1)
        XCTAssertEqual(probe.checked.count, 1)
    }

    // MARK: - Failure mapping

    func testUnavailableMailAndBlankDraftDoNotReportDelivery() async {
        let delivery = FeedbackDelivery.email("support@example.com")
        do {
            _ = try await delivery.submit(self.apiSubmission, composeEmail: { _, _, _ in false })
            XCTFail("Unavailable mail must preserve an actionable failure")
        } catch {
            XCTAssertEqual(error as? FeedbackDelivery.Failure, .mailUnavailable)
        }
        let empty = FeedbackSubmission(email: "", message: "  ", category: .issue, appDetails: nil)
        do {
            _ = try await delivery.submit(empty, composeEmail: { _, _, _ in XCTFail("Empty draft composed"); return true })
            XCTFail("Empty draft accepted")
        } catch {
            XCTAssertEqual(error as? FeedbackClient.Failure, .invalid)
        }
    }

    func testSupportOnlyDistributionNeverComposesOrPosts() async {
        do {
            _ = try await FeedbackDelivery.support.submit(self.apiSubmission, composeEmail: { _, _, _ in XCTFail("Nothing to compose"); return true })
            XCTFail("Support-only delivery accepted a draft")
        } catch {
            XCTAssertEqual(error as? FeedbackClient.Failure, .notConfigured)
        }
    }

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

    // MARK: - PostHog delivery

    private func batchSession(status: Int) -> URLSession {
        PostHogBatchProtocol.reset(status: status)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PostHogBatchProtocol.self]
        return URLSession(configuration: configuration)
    }

    func testAnalyticsDeliverySendsOnlyTheFormTextAsOneFeedbackEvent() async throws {
        let session = self.batchSession(status: 200)
        defer { session.invalidateAndCancel() }
        let submission = FeedbackSubmission(email: "", message: "  Example report  ", category: .issue,
                                            appDetails: "Meeting platform: Zoom [zoom]")
        let outcome = try await FeedbackDelivery.analytics(self.analytics).submit(submission, session: session) { _, _, _ in
            XCTFail("PostHog delivery must not open mail")
            return false
        }

        XCTAssertEqual(outcome, .received)
        let request = try XCTUnwrap(PostHogBatchProtocol.requests.first)
        XCTAssertEqual(PostHogBatchProtocol.requests.count, 1)
        XCTAssertEqual(request.url?.absoluteString, "https://synthetic.invalid/batch")
        XCTAssertEqual(request.body["api_key"] as? String, "phc_feedback_fixture")
        let batch = try XCTUnwrap(request.body["batch"] as? [[String: Any]])
        XCTAssertEqual(batch.count, 1)
        // The signed distribution names the PostHog feedback survey, so the message is its answer.
        XCTAssertEqual(batch.first?["event"] as? String, "survey sent")
        let properties = try XCTUnwrap(batch.first?["properties"] as? [String: Any])
        XCTAssertEqual(properties["feedback_text"] as? String, "Example report\n\nMeeting platform: Zoom [zoom]")
        XCTAssertEqual(properties["feedback_category"] as? String, FeedbackCategory.issue.rawValue)
        XCTAssertEqual(properties["$process_person_profile"] as? Bool, false)
        XCTAssertEqual(properties["$ip"] as? String, "")
        XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(properties["distinct_id"] as? String)))
        XCTAssertEqual(properties["$survey_id"] as? String, AppBrand.distribution.feedbackSurveyID)
        XCTAssertEqual(Set(properties.keys), AnalyticsUploadTransport.feedbackPropertyKeys.subtracting(["app_version"])
            .union(AnalyticsUploadTransport.surveyPropertyKeys.subtracting(["$survey_response_2"])).union([
                "$process_person_profile", "$geoip_disable", "$ip", "app_bundle_id", "app_product",
            ]))
    }

    func testFeedbackEventDropsPropertiesOutsideItsAllowlist() throws {
        var item = try FeedbackDelivery.analyticsItem(
            for: FeedbackSubmission(email: "", message: "Example", category: .idea, appDetails: nil), appVersion: "0.5.2"
        )
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: item.payload) as? [String: Any])
        var properties = try XCTUnwrap(payload["properties"] as? [String: Any])
        properties["email_id"] = "user@example.com"
        properties["meeting_count"] = 3
        payload["properties"] = properties
        item = AnalyticsOutboxItem(id: item.id, payload: try JSONSerialization.data(withJSONObject: payload))

        let request = try AnalyticsUploadTransport.request(items: [item], config: self.analytics)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let sent = try XCTUnwrap((body["batch"] as? [[String: Any]])?.first?["properties"] as? [String: Any])
        XCTAssertNil(sent["email_id"])
        XCTAssertNil(sent["meeting_count"], "Usage counters belong to detailed analytics, not to feedback")
        XCTAssertEqual(sent["feedback_text"] as? String, "Example")
        XCTAssertEqual(sent["app_version"] as? String, "0.5.2")
    }

    func testFeedbackWithASurveyIsOneCompletedPostHogSurveyAnswer() throws {
        let surveyID = "0193a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"
        let item = try FeedbackDelivery.analyticsItem(
            for: FeedbackSubmission(email: "", message: "Example idea", category: .idea, appDetails: nil),
            appVersion: "0.5.3", surveyID: surveyID
        )
        let request = try AnalyticsUploadTransport.request(items: [item], config: self.analytics)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let event = try XCTUnwrap((body["batch"] as? [[String: Any]])?.first)
        XCTAssertEqual(event["event"] as? String, "survey sent")
        let sent = try XCTUnwrap(event["properties"] as? [String: Any])
        XCTAssertEqual(sent["$survey_id"] as? String, surveyID)
        XCTAssertEqual(sent["$survey_response"] as? String, "Example idea")
        XCTAssertEqual(sent["$survey_response_1"] as? String, FeedbackCategory.idea.rawValue)
        XCTAssertEqual(sent["$survey_submission_id"] as? String, item.id)
        XCTAssertEqual(sent["$survey_completed"] as? Bool, true)
        XCTAssertEqual(sent["feedback_text"] as? String, "Example idea", "The Slack destination keeps reading the plain field")
        XCTAssertEqual(sent["$process_person_profile"] as? Bool, false)
    }

    func testDistributionRejectsASurveyThatIsNotAnID() {
        var distribution = BrandDistribution.unconfigured
        distribution.feedbackSurveyID = "not a survey"
        XCTAssertThrowsError(try distribution.validate())
        distribution.feedbackSurveyID = "0193a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"
        XCTAssertNoThrow(try distribution.validate())
    }

    func testAnalyticsFormConfirmsAcceptedFeedbackAndKeepsTheDraftWhenRejected() async throws {
        let session = self.batchSession(status: 400)
        defer { session.invalidateAndCancel() }
        let form = self.model(.analytics(self.analytics), session: session) { _, _, _ in
            XCTFail("PostHog delivery must not open mail")
            return false
        }
        XCTAssertFalse(form.showsEmailField)
        XCTAssertNil(form.recipient)
        form.message = "Example"
        await form.submit()
        XCTAssertFalse(form.sent)
        XCTAssertEqual(form.error, FeedbackDelivery.Failure.messageRejected.localizedDescription)
        XCTAssertEqual(form.message, "Example")

        PostHogBatchProtocol.reset(status: 200)
        await form.submit()
        XCTAssertTrue(form.sent)
        XCTAssertNil(form.error)
        XCTAssertEqual(form.message, "")
    }

    // MARK: - Form flow (what the send button drives)

    func testFormFlowMapsEveryOutcomeToWhatTheFormShows() async throws {
        let mail = FeedbackDelivery.email("hello@pichi.ai")
        let draft = FeedbackSubmission(email: "", message: "Example", category: .issue, appDetails: nil)
        var composed = 0
        let handed = await mail.perform(draft, composeEmail: { _, _, _ in composed += 1; return true })
        XCTAssertEqual(handed, .handedToMail, "A mail handoff must not show the received confirmation")
        XCTAssertEqual(composed, 1)
        let unavailable = await mail.perform(draft, composeEmail: { _, _, _ in false })
        XCTAssertEqual(unavailable, .failed(FeedbackDelivery.Failure.mailUnavailable.localizedDescription))
        let blank = await mail.perform(FeedbackSubmission(email: "", message: " ", category: .issue, appDetails: nil), composeEmail: { _, _, _ in true })
        XCTAssertEqual(blank, .failed(FeedbackClient.Failure.invalid.localizedDescription))
        let support = await FeedbackDelivery.support.perform(draft, composeEmail: { _, _, _ in true })
        XCTAssertEqual(support, .failed(FeedbackClient.Failure.notConfigured.localizedDescription))

        let session = self.isolatedSession()
        defer { session.invalidateAndCancel() }
        let endpoint = FeedbackDelivery.endpoint(try XCTUnwrap(URL(string: "https://example.invalid/feedback")))
        let received = await endpoint.perform(self.apiSubmission, session: session, composeEmail: { _, _, _ in XCTFail("No mail for an API"); return true })
        XCTAssertEqual(received, .received)
    }

    func testFailedDeliveryLogsMethodAndCodeWithoutTheDraft() async {
        var lines: [String] = []
        var reports: [String] = []
        let report: @MainActor @Sendable (Error) -> Void = { reports.append(MeetingSessionFailure.diagnosticCode(for: $0)) }
        let draft = FeedbackSubmission(email: "", message: "Private feedback text", category: .issue, appDetails: nil)
        let mail = FeedbackDelivery.email("hello@pichi.ai")
        _ = await mail.perform(draft, composeEmail: { _, _, _ in false }, log: { lines.append($0) }, reportError: report)
        _ = await mail.perform(draft, composeEmail: { _, _, _ in true }, log: { lines.append($0) }, reportError: report)
        let session = self.batchSession(status: 429)
        defer { session.invalidateAndCancel() }
        let noMail: FeedbackDelivery.MailComposer = { _, _, _ in
            XCTFail("PostHog delivery must not open mail")
            return false
        }
        _ = await FeedbackDelivery.analytics(self.analytics).perform(
            draft,
            session: session,
            composeEmail: noMail,
            log: { lines.append($0) },
            reportError: report
        )
        let mailDomain = (FeedbackDelivery.Failure.mailUnavailable as NSError).domain
        let clientDomain = (FeedbackClient.Failure.rateLimited as NSError).domain
        XCTAssertEqual(lines, [
            "Feedback delivery outcome=failed method=email errorCode=\(mailDomain).mailUnavailable",
            "Feedback delivery outcome=failed method=analytics errorCode=\(clientDomain).rateLimited",
        ])
        XCTAssertEqual(reports, ["\(mailDomain).mailUnavailable", "\(clientDomain).rateLimited"])
    }

    // MARK: - Form model (what FeedbackView renders and drives)

    private func model(_ delivery: FeedbackDelivery, session: URLSession = .shared,
                       composer: @escaping FeedbackDelivery.MailComposer) -> FeedbackFormModel {
        FeedbackFormModel(delivery: delivery, session: session, composeEmail: composer)
    }

    // MARK: - Meeting platform

    private let meetingPlatforms = [FeedbackMeetingPlatformOption(id: "zoom", name: "Zoom"),
                                    FeedbackMeetingPlatformOption(id: "yandex-telemost", name: "Яндекс Телемост")]

    private func meetingForm(recent: FeedbackMeetingContext?, drafts: @escaping (String) -> Void) -> FeedbackFormModel {
        FeedbackFormModel(delivery: .email("team@example.com"), session: self.isolatedSession(), meetingPlatforms: self.meetingPlatforms,
                          loadRecentMeeting: { recent }, composeEmail: { _, _, body in drafts(body); return true })
    }

    func testCorrectedMeetingPlatformOmitsDetectionWhenDetailsAreOff() async {
        var drafts: [String] = []
        let form = self.meetingForm(recent: .init(moduleID: "zoom", mode: .onlineCall)) { drafts.append($0) }
        await form.prefillMeetingPlatform()
        XCTAssertEqual(form.meetingPlatform, .module("zoom"), "Today's recording preselects its detected call")
        form.meetingPlatform = .module("yandex-telemost")
        form.message = "Example"
        await form.submit()
        XCTAssertEqual(drafts, ["Example\n\nMeeting platform: Яндекс Телемост [yandex-telemost]"])
    }

    func testRecordingWithoutAListedCallDisclosesOnlyOther() async {
        for moduleID in [nil, "vk-teams"] as [String?] {
            var drafts: [String] = []
            let form = self.meetingForm(recent: .init(moduleID: moduleID, mode: .onlineCall)) { drafts.append($0) }
            await form.prefillMeetingPlatform()
            XCTAssertEqual(form.meetingPlatform, .other, "A call outside the list cannot be shown as a listed one")
            form.message = "Example"
            await form.submit()
            XCTAssertEqual(drafts, ["Example\n\nMeeting platform: other"])
        }
    }

    func testFeedbackWithoutTodaysRecordingIsNotAboutAMeetingUntilChosen() async {
        var drafts: [String] = []
        let form = self.meetingForm(recent: nil) { drafts.append($0) }
        await form.prefillMeetingPlatform()
        XCTAssertEqual(form.meetingPlatform, .notAboutMeeting)
        form.message = "Example"
        await form.submit()
        form.meetingPlatform = .module("zoom")
        await form.submit()
        XCTAssertEqual(drafts, ["Example", "Example\n\nMeeting platform: Zoom [zoom]"])
    }

    func testPrefillKeepsAPlatformChosenWhileItLoads() async {
        let form = self.meetingForm(recent: .init(moduleID: "zoom", mode: .onlineCall)) { _ in }
        form.meetingPlatform = .module("yandex-telemost")
        await form.prefillMeetingPlatform()
        XCTAssertEqual(form.meetingPlatform, .module("yandex-telemost"))
        XCTAssertEqual(form.recentMeeting?.moduleID, "zoom", "The detected call still reaches the draft")
    }

    func testMeetingPlatformsOfferOnlyWorkingCallModules() {
        let ids = FeedbackMeetingPlatformOption.available.map(\.id)
        XCTAssertTrue(Set(["zoom", "google-meet", "yandex-telemost"]).isSubset(of: ids))
        XCTAssertTrue(Set(["vk-teams", "trueconf", "linphone"]).isDisjoint(with: ids), "Research-only modules cannot observe a call")
    }

    // MARK: - Profile code

    private func codeForm(session: URLSession, id: @escaping @Sendable () -> String?) -> FeedbackFormModel {
        FeedbackFormModel(
            delivery: .analytics(self.analytics),
            session: session,
            meetingPlatforms: self.meetingPlatforms,
            loadRecentMeeting: { .init(moduleID: "zoom", mode: .onlineCall) },
            loadProfileID: id,
            composeEmail: { _, _, _ in XCTFail("PostHog delivery must not open mail"); return false }
        )
    }

    private func sentProperties() throws -> [String: Any] {
        let batch = try XCTUnwrap(PostHogBatchProtocol.requests.last?.body["batch"] as? [[String: Any]])
        XCTAssertEqual(batch.count, 1)
        XCTAssertEqual(batch.first?["event"] as? String, "survey sent")
        return try XCTUnwrap(batch.first?["properties"] as? [String: Any])
    }

    func testProfileCodeAndVersionsAreIndependentInBothSurveyAndSlackFields() async throws {
        let session = self.batchSession(status: 200)
        defer { session.invalidateAndCancel() }
        let id = "F2B19E9A-002B-45DE-A7B2-0752C844F100"
        let form = self.codeForm(session: session) { id }
        await form.prefillMeetingPlatform()
        XCTAssertEqual(form.profileCode, "F2B19E9A")
        XCTAssertFalse(form.includeProfileCode)
        XCTAssertFalse(form.includeDetails)
        XCTAssertTrue(PostHogBatchProtocol.requests.isEmpty)
        var messages = Set<String>()
        for (code, details) in [(false, false), (true, false), (false, true), (true, true)] {
            form.message = "Example"
            form.includeProfileCode = code
            form.includeDetails = details
            await form.submit()
            let sent = try self.sentProperties()
            let text = try XCTUnwrap(sent["feedback_text"] as? String)
            XCTAssertEqual(sent["$survey_response"] as? String, text)
            XCTAssertEqual(sent["$survey_response_1"] as? String, sent["feedback_category"] as? String)
            XCTAssertTrue(text.contains("Meeting platform: Zoom [zoom]"))
            XCTAssertEqual(text.contains("Detected: zoom, onlineCall"), details)
            XCTAssertEqual(text.contains("App profile code: F2B19E9A"), code)
            XCTAssertEqual(text.contains(FeedbackSubmission.appDetails), details)
            XCTAssertEqual(sent["app_version"] != nil, details)
            XCTAssertFalse(String(describing: sent).contains(id))
            XCTAssertTrue(messages.insert(try XCTUnwrap(sent["distinct_id"] as? String)).inserted)
            XCTAssertFalse(form.includeProfileCode)
            XCTAssertFalse(form.includeDetails)
        }
    }

    func testRetryAfterOptOutCannotAttachAnOldOrReplacementProfileCode() async throws {
        let session = self.batchSession(status: 429)
        defer { session.invalidateAndCancel() }
        let reports = try AnalyticsTestReports()
        let store = try reports.store(.detailed)
        let form = self.codeForm(session: session) { store.installID }
        let code = try XCTUnwrap(form.profileCode)
        form.message = "Example"
        form.includeProfileCode = true
        await form.submit()
        XCTAssertFalse(form.sent)
        XCTAssertEqual(form.message, "Example")
        XCTAssertTrue(try XCTUnwrap(self.sentProperties()["feedback_text"] as? String).contains(code))
        try await reports.setEnabled(false, for: .detailed)
        XCTAssertNil(form.profileCode)
        XCTAssertFalse(form.includeProfileCode)
        try await reports.setEnabled(true, for: .detailed)
        XCTAssertNotNil(form.profileCode)
        XCTAssertFalse(form.includeProfileCode)
        PostHogBatchProtocol.reset(status: 200)
        await form.submit()
        XCTAssertTrue(form.sent)
        XCTAssertEqual(try self.sentProperties()["feedback_text"] as? String, "Example")
        XCTAssertNil(try self.sentProperties()["app_version"])
    }

    func testDraftAndCodeStayWithTheProfileThatOpenedTheForm() async throws {
        let session = self.batchSession(status: 200)
        defer { session.invalidateAndCancel() }
        let previous = PrivateProfileStorage.current
        let admitted = PrivateProfileStorage.acceptsNewWork
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            PrivateProfileStorage.select(previous)
            if !admitted { PrivateProfileStorage.closeAdmission() }
            try? FileManager.default.removeItem(at: directory)
        }
        let form = self.codeForm(session: session) { "F2B19E9A-002B-45DE-A7B2-0752C844F100" }
        form.message = "DraftMarker"
        form.includeProfileCode = true
        XCTAssertTrue(form.canSend)
        PrivateProfileStorage.closeAdmission()
        XCTAssertNil(form.profileCode)
        XCTAssertFalse(form.canSend)
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: directory))
        await form.prefillMeetingPlatform()
        XCTAssertNil(form.recentMeeting)
        XCTAssertFalse(form.includeProfileCode)
        await form.submit()
        XCTAssertFalse(form.sent)
        XCTAssertTrue(PostHogBatchProtocol.requests.isEmpty)
    }

    func testReplacingAPrefilledNoteRequiresANewProfileChoice() {
        let session = self.isolatedSession()
        defer { session.invalidateAndCancel() }
        let form = self.codeForm(session: session) { "F2B19E9A-002B-45DE-A7B2-0752C844F100" }
        form.includeProfileCode = true
        form.take(FeedbackDraft(category: .idea, message: "New note", includeDetails: false))
        XCTAssertFalse(form.includeProfileCode)
        XCTAssertEqual(form.draft.body, "New note")
    }

    func testNoCodeForAnInvalidIdentifierOrNonAnalyticsDestination() {
        let session = self.isolatedSession()
        defer { session.invalidateAndCancel() }
        for id in ["", "NameMarker", "/private/PathMarker"] {
            let form = self.codeForm(session: session) { id }
            form.includeProfileCode = true
            XCTAssertNil(form.profileCode)
            XCTAssertNil(form.draft.appDetails)
        }
        for delivery in [FeedbackDelivery.support, .email("test@example.invalid"), .analytics(self.noAnalytics)] {
            let form = FeedbackFormModel(delivery: delivery, loadProfileID: {
                XCTFail("A route without analytics must not create or read an identity")
                return nil
            })
            form.includeProfileCode = true
            XCTAssertNil(form.profileCode)
            XCTAssertNil(form.draft.appDetails)
        }
    }

    func testCancelledFeedbackDoesNotReportAnErrorOrStartARequest() async {
        let session = self.batchSession(status: 200)
        defer { session.invalidateAndCancel() }
        let form = self.codeForm(session: session) { UUID().uuidString }
        form.message = "Example"
        let task = Task { @MainActor in await form.submit() }
        task.cancel()
        await task.value
        let result = await form.delivery.perform(
            form.draft,
            isStillAllowed: { false },
            session: session,
            log: { _ in XCTFail("No failure log for cancellation") },
            reportError: { _ in XCTFail("No error event for cancellation") }
        )
        XCTAssertEqual(result, .cancelled)
        XCTAssertFalse(form.sent)
        XCTAssertFalse(form.sending)
        XCTAssertEqual(form.message, "Example")
        XCTAssertTrue(PostHogBatchProtocol.requests.isEmpty)
    }

    func testTransportCancellationPreservesDraftWithoutAnotherErrorReport() async {
        let session = self.batchSession(status: NSURLErrorCancelled)
        defer { session.invalidateAndCancel() }
        let delivery = FeedbackDelivery.analytics(self.analytics)
        let draft = FeedbackSubmission(email: "", message: "Example", category: .issue, appDetails: nil)
        let result = await delivery.perform(
            draft,
            session: session,
            log: { _ in XCTFail("Do not log a cancelled request as an error") },
            reportError: { _ in XCTFail("Do not count cancellation as a failed send") }
        )
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(PostHogBatchProtocol.requests.count, 1)
        let form = self.codeForm(session: session) { "F2B19E9A-002B-45DE-A7B2-0752C844F100" }
        form.message = draft.message
        form.includeProfileCode = true
        await form.submit()
        XCTAssertEqual(form.message, draft.message)
        XCTAssertFalse(form.sent)
        XCTAssertNil(form.error)
        XCTAssertFalse(form.includeProfileCode)
    }

    func testProfileSwitchesDriveTheActualFormBeforeSend() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let session = self.batchSession(status: 200)
        defer { session.invalidateAndCancel() }
        let form = self.codeForm(session: session) { "F2B19E9A-002B-45DE-A7B2-0752C844F100" }
        let size = NSSize(width: 680, height: 1100)
        let host = NSHostingView(rootView: FeedbackView(model: form).frame(width: size.width, height: size.height).appTheme(.light))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        for _ in 0..<100 where AccessibilityTree.switches(under: host).count != 2 {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        let switches = AccessibilityTree.switches(under: host)
        XCTAssertEqual(switches.map { AccessibilityTree.isOn($0) }, [false, false])
        AccessibilityTree.press(try XCTUnwrap(switches.last))
        XCTAssertTrue(form.includeProfileCode)
        XCTAssertFalse(form.includeDetails)
        form.message = "Example"
        await form.submit()
        XCTAssertTrue(try XCTUnwrap(self.sentProperties()["feedback_text"] as? String).contains("F2B19E9A"))
        XCTAssertNil(try self.sentProperties()["app_version"])
    }

    func testAppDetailsNameTheSelectedModels() throws {
        let name = "FeedbackAppDetailsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        self.addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .productionDefault
        XCTAssertTrue(FeedbackSubmission.appDetails(settings: settings).hasSuffix("Meeting model: \(MeetingBackendID.productionDefault.rawValue)"))
        settings.meetingTranscriptionBackendID = MeetingBackendID(rawValue: "/private/ModelMarker")
        let details = FeedbackSubmission.appDetails(settings: settings)
        XCTAssertTrue(details.hasSuffix("\nDictation model: \(SettingsStore.SpeechModel.parakeetTDTv2.rawValue)\nMeeting model: custom_model"))
    }

    func testMailFormGatesShowRecipientAndDraftButtonWithoutEmailField() {
        let mail = self.model(.email("hello@pichi.ai")) { _, _, _ in true }
        XCTAssertFalse(mail.showsEmailField, "A mail draft needs no reply address field")
        XCTAssertTrue(mail.sendsThroughMail)
        XCTAssertEqual(mail.recipient, "hello@pichi.ai")
        XCTAssertFalse(mail.canSend, "A blank message cannot be sent")
        mail.message = "Example"
        XCTAssertTrue(mail.canSend)

        let endpoint = self.model(.endpoint(URL(string: "https://example.invalid/feedback")!)) { _, _, _ in true }
        XCTAssertTrue(endpoint.showsEmailField)
        XCTAssertFalse(endpoint.sendsThroughMail)
        XCTAssertNil(endpoint.recipient)

        let support = self.model(.support) { _, _, _ in true }
        XCTAssertFalse(support.showsEmailField)
        support.message = "Example"
        XCTAssertFalse(support.canSend)
    }

    func testMailFormSubmitHandsDraftOverKeepsMessageAndNeverConfirms() async {
        var drafts: [(String, String, String)] = []
        let form = self.model(.email("hello@pichi.ai")) { recipient, subject, body in
            drafts.append((recipient, subject, body)); return true
        }
        form.category = .idea
        form.message = "  Example report  "
        form.includeDetails = true
        await form.submit()
        XCTAssertEqual(drafts.count, 1)
        XCTAssertEqual(drafts.first?.0, "hello@pichi.ai")
        XCTAssertEqual(drafts.first?.1, FeedbackDelivery.subject(for: .idea))
        XCTAssertEqual(drafts.first?.2, "Example report\n\n" + FeedbackSubmission.appDetails)
        XCTAssertFalse(form.sent, "A handoff must not claim receipt")
        XCTAssertNil(form.error)
        XCTAssertEqual(form.message, "  Example report  ", "The draft stays until the user sends it")
        XCTAssertTrue(form.includeDetails)
        XCTAssertFalse(form.sending)
    }

    func testMailFormKeepsRecipientAndDraftWhenMailCannotOpenThenRecovers() async {
        final class Mail { var available = false; var attempts = 0 }
        let mail = Mail()
        let form = self.model(.email("hello@pichi.ai")) { _, _, _ in mail.attempts += 1; return mail.available }
        form.message = "Example"
        await form.submit()
        XCTAssertEqual(mail.attempts, 1)
        XCTAssertEqual(form.error, FeedbackDelivery.Failure.mailUnavailable.localizedDescription)
        XCTAssertEqual(form.recipient, "hello@pichi.ai", "The address stays available to show next to the error")
        XCTAssertEqual(form.message, "Example")
        XCTAssertFalse(form.sent)
        mail.available = true
        await form.submit()
        XCTAssertNil(form.error, "A later successful handoff clears the error")
        XCTAssertEqual(mail.attempts, 2)
    }

    func testMailFormIgnoresBlankSubmissions() async {
        var attempts = 0
        let form = self.model(.email("hello@pichi.ai")) { _, _, _ in attempts += 1; return true }
        form.message = "   "
        await form.submit()
        XCTAssertEqual(attempts, 0)
    }

    func testEndpointFormPostsConfirmsAndClearsTheDraft() async throws {
        let session = self.isolatedSession()
        defer { session.invalidateAndCancel() }
        let form = self.model(.endpoint(try XCTUnwrap(URL(string: "https://example.invalid/feedback"))), session: session) { _, _, _ in
            XCTFail("An HTTPS collector must not open mail"); return true
        }
        form.message = "Example"
        form.email = "user@example.com"
        form.includeDetails = true
        await form.submit()
        XCTAssertTrue(form.sent)
        XCTAssertNil(form.error)
        XCTAssertEqual(form.message, "")
        XCTAssertEqual(form.email, "")
        XCTAssertFalse(form.includeDetails)
    }

    func testSupportOnlyFormCannotSubmit() async {
        let form = self.model(.support) { _, _, _ in XCTFail("Nothing to compose"); return true }
        form.message = "Example"
        await form.submit()
        XCTAssertFalse(form.sent)
        XCTAssertNil(form.error)
    }

    func testFeedbackPageRenders() {
        let page = NSHostingView(rootView: FeedbackView(model: self.model(.email("hello@pichi.ai")) { _, _, _ in true }).frame(width: 640, height: 900))
        XCTAssertGreaterThan(page.fittingSize.width, 0)
    }

    func testHistoryReportOpensFeedbackFormWithoutPreparingAnExample() {
        var openedFeedbackForm = 0
        TranscriptionFeedbackReporter.presentReport(
            openExample: { XCTFail("No dictation text should be prepared for an unconfigured collector") },
            openFeedbackForm: { openedFeedbackForm += 1 }
        )
        XCTAssertEqual(openedFeedbackForm, 1)
    }
}

private final class PostHogBatchProtocol: URLProtocol {
    struct Request {
        let url: URL?
        let body: [String: Any]
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var status = 200
    private nonisolated(unsafe) static var recorded: [Request] = []

    static var requests: [Request] { self.lock.withLock { self.recorded } }

    static func reset(status: Int) {
        self.lock.withLock {
            self.status = status
            self.recorded = []
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = self.request.httpBody ?? Data()
        if data.isEmpty, let stream = self.request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
        }
        let body = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let status = Self.lock.withLock {
            Self.recorded.append(Request(url: self.request.url, body: body))
            return Self.status
        }
        if status == NSURLErrorCancelled {
            self.client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        guard let url = self.request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            self.client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: Data(#"{"status":1}"#.utf8))
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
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
