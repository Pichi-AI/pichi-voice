import AppKit
import Foundation
import SwiftUI

/// Chooses how the native feedback form reaches the team. A distribution with an HTTPS collector keeps
/// the upstream POST. One with only a support address hands a mail draft to the user, who sends it.
/// Only the HTTPS service can acknowledge receipt, so a mail handoff never claims delivery.
enum FeedbackDelivery: Equatable {
    case endpoint(URL), email(String), support

    /// The delivery of the running distribution.
    static var configured: Self { Self(distribution: AppBrand.distribution) }

    init(distribution: BrandDistribution) {
        if let endpoint = distribution.feedbackEndpoint.flatMap(URL.init(string:)) {
            self = .endpoint(endpoint)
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
        case .email: submission.hasValidMessage
        case .support: false
        }
    }

    enum Outcome: Equatable { case received, handedToMail }

    /// A mail draft: recipient, subject and body. Returns false when no mail app can take it.
    typealias MailComposer = @MainActor (_ recipient: String, _ subject: String, _ body: String) -> Bool

    @MainActor
    func submit(
        _ submission: FeedbackSubmission,
        session: URLSession = .shared,
        composeEmail: MailComposer = FeedbackDelivery.openMailDraft
    ) async throws -> Outcome {
        switch self {
        case let .endpoint(url):
            try await FeedbackClient(session: session, endpoint: url).send(submission)
            return .received
        case let .email(recipient):
            guard submission.hasValidMessage else { throw FeedbackClient.Failure.invalid }
            let category = AppLocalization.text(submission.category.rawValue)
            let body = [submission.trimmedMessage, submission.appDetails].compactMap { $0 }.joined(separator: "\n\n")
            guard composeEmail(recipient, "\(AppBrand.appName): \(category)", body) else {
                throw FeedbackClient.Failure.mailUnavailable
            }
            return .handedToMail
        case .support:
            throw FeedbackClient.Failure.notConfigured
        }
    }

    /// What the form shows after a send attempt.
    enum Result: Equatable { case received, handedToMail, failed(String) }

    @MainActor
    func perform(
        _ submission: FeedbackSubmission,
        session: URLSession = .shared,
        composeEmail: MailComposer = FeedbackDelivery.openMailDraft
    ) async -> Result {
        do {
            switch try await self.submit(submission, session: session, composeEmail: composeEmail) {
            case .received: return .received
            case .handedToMail: return .handedToMail
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    @MainActor
    static func openMailDraft(recipient: String, subject: String, body: String) -> Bool {
        guard let mail = NSSharingService(named: .composeEmail), mail.canPerform(withItems: [body]) else { return false }
        mail.recipients = [recipient]
        mail.subject = subject
        mail.perform(withItems: [body])
        return true
    }
}

/// Opens the public bug form without preparing any dictation text or private data.
struct FeedbackBugReportLink: View {
    @Environment(\.openURL) private var openURL
    var destination: URL = AppBrand.issueReportURL

    var body: some View {
        Button("Open bug report form") { Self.open(self.destination, using: self.openURL) }
            .buttonStyle(.link)
    }

    /// The button action, separate from the view so it can be driven without a window.
    static func open(_ destination: URL, using openURL: OpenURLAction) {
        openURL(destination)
    }
}
