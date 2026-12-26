import AppKit
import Foundation

/// Chooses how the native feedback form reaches the team. A distribution with an HTTPS collector keeps
/// the upstream POST. A build with analytics sends the message as one PostHog event. One with only a
/// support address hands a mail draft to the user, who sends it.
/// Only the HTTPS services can acknowledge receipt, so a mail handoff never claims delivery.
enum FeedbackDelivery: Equatable {
    case endpoint(URL), analytics(AnalyticsConfig), email(String), support

    /// The delivery of the running distribution.
    static var configured: Self { Self(distribution: AppBrand.distribution) }

    init(distribution: BrandDistribution, analytics: AnalyticsConfig = .fromBundle()) {
        if let endpoint = distribution.feedbackEndpoint.flatMap(URL.init(string:)) {
            self = .endpoint(endpoint)
        } else if analytics.isConfigured {
            self = .analytics(analytics)
        } else if let recipient = distribution.feedbackEmail {
            self = .email(recipient)
        } else {
            self = .support
        }
    }

    /// Whether the send button may act on this draft.
    func accepts(_ submission: FeedbackSubmission) -> Bool {
        switch self {
        case .endpoint: submission.isValid
        case .analytics, .email: submission.hasValidMessage
        case .support: false
        }
    }

    enum Outcome: Equatable { case received, handedToMail }

    /// Failures owned by the mail handoff and the PostHog delivery; endpoint and validation failures keep the upstream client's errors.
    enum Failure: LocalizedError, Equatable {
        case mailUnavailable
        case messageRejected

        var errorDescription: String? {
            switch self {
            case .mailUnavailable: AppLocalization.text("Couldn’t open your mail app. Your draft is still here.")
            case .messageRejected: AppLocalization.text("The server couldn’t accept this message. Check its length. Your draft is still here.")
            }
        }
    }

    /// The draft subject: the app name and the category in the interface language.
    static func subject(for category: FeedbackCategory, language: PichiInterfaceLanguage = AppLocalization.language) -> String {
        "\(AppBrand.appName): \(AppLocalization.text(category.rawValue, language: language, bundle: .main))"
    }

    /// A mail draft: recipient, subject and body. Returns false when no mail app can take it.
    typealias MailComposer = @MainActor (_ recipient: String, _ subject: String, _ body: String) -> Bool

    /// The analytics token never follows a redirect or shares cookies with other requests.
    var defaultSession: URLSession {
        if case .analytics = self { AnalyticsUploadTransport.session } else { .shared }
    }

    @MainActor
    func submit(
        _ submission: FeedbackSubmission,
        includesAppVersion: Bool = false,
        isStillAllowed: @Sendable () -> Bool = { true },
        session: URLSession? = nil,
        language: PichiInterfaceLanguage = AppLocalization.language,
        composeEmail: MailComposer = FeedbackDelivery.openMailDraft
    ) async throws -> Outcome {
        try Task.checkCancellation()
        guard isStillAllowed() else { throw CancellationError() }
        let session = session ?? self.defaultSession
        switch self {
        case let .endpoint(url):
            try await FeedbackClient(session: session, endpoint: url).send(submission)
            return .received
        case let .analytics(config):
            guard submission.hasValidMessage else { throw FeedbackClient.Failure.invalid }
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            let item = try Self.analyticsItem(for: submission, appVersion: includesAppVersion ? version : nil,
                                              surveyID: AppBrand.distribution.feedbackSurveyID)
            try await Self.post(item, through: config, session: session, isStillAllowed: isStillAllowed)
            return .received
        case let .email(recipient):
            guard submission.hasValidMessage else { throw FeedbackClient.Failure.invalid }
            guard composeEmail(recipient, Self.subject(for: submission.category, language: language), submission.body) else {
                throw Failure.mailUnavailable
            }
            return .handedToMail
        case .support:
            throw FeedbackClient.Failure.notConfigured
        }
    }

    /// What the form shows after a send attempt.
    enum FormResult: Equatable { case received, handedToMail, cancelled, failed(String) }

    @MainActor
    func perform(
        _ submission: FeedbackSubmission,
        includesAppVersion: Bool = false,
        isStillAllowed: @Sendable () -> Bool = { true },
        session: URLSession? = nil,
        language: PichiInterfaceLanguage = AppLocalization.language,
        composeEmail: MailComposer = FeedbackDelivery.openMailDraft,
        log: (String) -> Void = { DebugLogger.shared.info($0, source: "Feedback") },
        reportError: @MainActor (Error) -> Void = { AnalyticsService.shared.recordError($0, area: .feedback) }
    ) async -> FormResult {
        do {
            switch try await self.submit(submission, includesAppVersion: includesAppVersion, isStillAllowed: isStillAllowed,
                                         session: session, language: language, composeEmail: composeEmail) {
            case .received: return .received
            case .handedToMail: return .handedToMail
            }
        } catch {
            guard !(error is CancellationError), !Task.isCancelled, isStillAllowed() else { return .cancelled }
            log("Feedback delivery outcome=failed method=\(self.method) errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))")
            reportError(error)
            return .failed(error.localizedDescription)
        }
    }

    private var method: String {
        switch self {
        case .endpoint: "endpoint"
        case .analytics: "analytics"
        case .email: "email"
        case .support: "support"
        }
    }

    /// One message as a PostHog event. With a survey ID it is a `survey sent` answer to that API survey
    /// (text first, category second), so it appears in PostHog Surveys; otherwise a `feedback_submitted` event.
    /// Both keep the plain feedback fields that the Slack destination reads.
    static func analyticsItem(for submission: FeedbackSubmission, appVersion: String?, surveyID: String? = nil) throws -> AnalyticsOutboxItem {
        var properties: [String: Any] = ["feedback_category": submission.category.rawValue, "feedback_text": submission.body]
        if surveyID != nil {
            properties["$survey_response"] = submission.body
            properties["$survey_response_1"] = submission.category.rawValue
        }
        return try Self.analyticsItem(properties, appVersion: appVersion, surveyID: surveyID)
    }

    /// Adds the fields every such event carries: random IDs, the platform and, for an answer, its survey.
    /// The IDs are new unless a second try of the same answer repeats them.
    static func analyticsItem(
        _ answer: [String: Any], appVersion: String?, surveyID: String?,
        eventID: String = UUID().uuidString.lowercased(), distinctID: String = UUID().uuidString.lowercased()
    ) throws -> AnalyticsOutboxItem {
        var properties = answer
        properties["distinct_id"] = distinctID
        properties["platform"] = "macos"
        properties["$os"] = "macOS"
        properties["app_version"] = appVersion
        if let surveyID {
            properties["$survey_id"] = surveyID
            properties["$survey_submission_id"] = eventID
            properties["$survey_completed"] = true
        }
        let event: AnalyticsEvent = surveyID == nil ? .feedbackSubmitted : .surveySent
        let payload: [String: Any] = ["uuid": eventID, "event": event.rawValue, "properties": properties]
        return AnalyticsOutboxItem(id: eventID, payload: try JSONSerialization.data(withJSONObject: payload))
    }

    /// Posts one event the person chose to send and maps PostHog's answer to the form's failures.
    /// The in-app survey prompts send their answers the same way.
    static func post(
        _ item: AnalyticsOutboxItem, through config: AnalyticsConfig, session: URLSession,
        isStillAllowed: @Sendable () -> Bool = { true }
    ) async throws {
        let status: Int
        do {
            status = try await AnalyticsUploadTransport.send(items: [item], config: config, session: session,
                                                              isStillAllowed: isStillAllowed)
        } catch {
            if error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            throw FeedbackClient.Failure.connection
        }
        switch status {
        case 200...299: return
        case 429: throw FeedbackClient.Failure.rateLimited
        case 400...499: throw Failure.messageRejected
        default: throw FeedbackClient.Failure.server
        }
    }

    /// Opens the system mail composer. When it is unavailable (for example a webmail default handler),
    /// falls back to the default `mailto:` handler.
    @MainActor
    static func openMailDraft(recipient: String, subject: String, body: String) -> Bool {
        self.openMailDraft(recipient: recipient, subject: subject, body: body, routes: .system)
    }

    /// The AppKit operations behind a mail handoff, replaceable in tests.
    struct MailRoutes {
        /// Hands the draft to the system compose service; false when no service can take it.
        var compose: @MainActor (_ recipient: String, _ subject: String, _ body: String) -> Bool
        /// Whether an application is registered for the URL.
        var canOpen: @MainActor (URL) -> Bool
        var open: @MainActor (URL) -> Bool

        @MainActor static let system = MailRoutes.sharing(through: { NSSharingService(named: .composeEmail) })

        /// Composes through the given sharing service and falls back to the default `mailto:` handler.
        @MainActor static func sharing(through service: @escaping @MainActor () -> NSSharingService?) -> MailRoutes {
            MailRoutes(
                compose: { recipient, subject, body in
                    guard let mail = service(), mail.canPerform(withItems: [body]) else { return false }
                    mail.recipients = [recipient]
                    mail.subject = subject
                    mail.perform(withItems: [body])
                    return true
                },
                canOpen: { NSWorkspace.shared.urlForApplication(toOpen: $0) != nil },
                open: { NSWorkspace.shared.open($0) }
            )
        }
    }

    @MainActor
    static func openMailDraft(recipient: String, subject: String, body: String, routes: MailRoutes) -> Bool {
        if routes.compose(recipient, subject, body) { return true }
        guard let url = Self.mailtoURL(recipient: recipient, subject: subject, body: body),
              routes.canOpen(url) else { return false }
        return routes.open(url)
    }

    static func mailtoURL(recipient: String, subject: String, body: String) -> URL? {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func escape(_ value: String) -> String { value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
        return URL(string: "mailto:\(escape(recipient).replacingOccurrences(of: "%40", with: "@"))?subject=\(escape(subject))&body=\(escape(body))")
    }
}

extension FeedbackSubmission {
    var trimmedMessage: String { self.message.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: String { [self.trimmedMessage, self.appDetails].compactMap { $0 }.joined(separator: "\n\n") }

    /// A message the mail draft can carry: not blank, within the same limits as the HTTPS form.
    var hasValidMessage: Bool {
        !self.trimmedMessage.isEmpty && self.message.utf16.count <= Self.messageLimit && self.content.utf16.count <= 5000
    }
}
