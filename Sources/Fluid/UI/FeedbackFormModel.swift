import Combine
import Foundation

/// State and send flow of the feedback form. `FeedbackView` renders it and forwards actions, so the
/// outcome handling and the gates below are exercised without a window.
@MainActor
final class FeedbackFormModel: ObservableObject {
    @Published var category: FeedbackCategory = .issue
    @Published var message = ""
    @Published var email = ""
    @Published var includeDetails = false
    @Published private(set) var sending = false
    @Published var sent = false
    @Published private(set) var error: String?

    let delivery: FeedbackDelivery
    private let session: URLSession
    private let composeEmail: FeedbackDelivery.MailComposer

    init(
        delivery: FeedbackDelivery? = nil,
        session: URLSession = .shared,
        composeEmail: @escaping FeedbackDelivery.MailComposer = FeedbackDelivery.openMailDraft
    ) {
        self.delivery = delivery ?? FeedbackDelivery.configured
        self.session = session
        self.composeEmail = composeEmail
    }

    var draft: FeedbackSubmission {
        FeedbackSubmission(
            email: self.email,
            message: self.message,
            category: self.category,
            appDetails: self.includeDetails ? FeedbackSubmission.appDetails : nil
        )
    }

    var canSend: Bool { self.delivery.accepts(self.draft) && !self.sending }

    /// Only the HTTPS service replies to a user, so only it asks for an address.
    var showsEmailField: Bool { if case .endpoint = self.delivery { true } else { false } }

    /// The public bug form complements the mail draft; other distributions keep their own flow.
    var showsBugReportLink: Bool { if case .email = self.delivery { true } else { false } }

    /// The recipient stays visible, also after a failed handoff, so the draft can be sent by hand.
    var recipient: String? { if case let .email(recipient) = self.delivery { recipient } else { nil } }

    var sendsThroughMail: Bool { self.recipient != nil }

    func submit() async {
        guard !self.sending, self.delivery.accepts(self.draft) else { return }
        let submission = self.draft
        self.sending = true
        self.error = nil
        defer { self.sending = false }
        switch await self.delivery.perform(submission, session: self.session, composeEmail: self.composeEmail) {
        case .received:
            self.sent = true
            self.message = ""
            self.email = ""
            self.includeDetails = false
        case .handedToMail:
            break
        case let .failed(message):
            self.error = message
        }
    }
}
