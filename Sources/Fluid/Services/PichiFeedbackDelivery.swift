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

    /// Failures owned by the mail handoff; endpoint and validation failures keep the upstream client's errors.
    enum Failure: LocalizedError, Equatable {
        case mailUnavailable

        var errorDescription: String? {
            AppLocalization.text("Couldn’t open your mail app. Your draft is still here.")
        }
    }

    /// The draft subject: the app name and the category in the interface language.
    static func subject(for category: FeedbackCategory, language: PichiInterfaceLanguage = AppLocalization.language) -> String {
        "\(AppBrand.appName): \(AppLocalization.text(category.rawValue, language: language, bundle: .main))"
    }

    /// A mail draft: recipient, subject and body. Returns false when no mail app can take it.
    typealias MailComposer = @MainActor (_ recipient: String, _ subject: String, _ body: String) -> Bool

    @MainActor
    func submit(
        _ submission: FeedbackSubmission,
        session: URLSession = .shared,
        language: PichiInterfaceLanguage = AppLocalization.language,
        composeEmail: MailComposer = FeedbackDelivery.openMailDraft
    ) async throws -> Outcome {
        switch self {
        case let .endpoint(url):
            try await FeedbackClient(session: session, endpoint: url).send(submission)
            return .received
        case let .email(recipient):
            guard submission.hasValidMessage else { throw FeedbackClient.Failure.invalid }
            let body = [submission.trimmedMessage, submission.appDetails].compactMap { $0 }.joined(separator: "\n\n")
            guard composeEmail(recipient, Self.subject(for: submission.category, language: language), body) else {
                throw Failure.mailUnavailable
            }
            return .handedToMail
        case .support:
            throw FeedbackClient.Failure.notConfigured
        }
    }

    /// What the form shows after a send attempt.
    enum FormResult: Equatable { case received, handedToMail, failed(String) }

    @MainActor
    func perform(
        _ submission: FeedbackSubmission,
        session: URLSession = .shared,
        language: PichiInterfaceLanguage = AppLocalization.language,
        composeEmail: MailComposer = FeedbackDelivery.openMailDraft
    ) async -> FormResult {
        do {
            switch try await self.submit(submission, session: session, language: language, composeEmail: composeEmail) {
            case .received: return .received
            case .handedToMail: return .handedToMail
            }
        } catch {
            return .failed(error.localizedDescription)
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

    /// A message the mail draft can carry: not blank, within the same limits as the HTTPS form.
    var hasValidMessage: Bool {
        !self.trimmedMessage.isEmpty && self.message.utf16.count <= Self.messageLimit && self.content.utf16.count <= 5000
    }
}
