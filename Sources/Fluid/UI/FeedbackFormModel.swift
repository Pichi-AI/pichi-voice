import Combine
import Foundation
import PichiCallObservation

enum FeedbackMeetingPlatform: Hashable {
    case notAboutMeeting
    case module(String)
    case other
}

struct FeedbackMeetingPlatformOption: Identifiable, Equatable {
    let id: String
    let name: String

    static var available: [Self] {
        MeetingCommunicationModuleHost.snapshot.registrations
            .map(\.module.descriptor)
            .filter { $0.validation != .researchOnly }
            .map { Self(id: $0.id, name: $0.displayName) }
    }
}

struct FeedbackMeetingContext: Equatable {
    var moduleID: String?
    var applicationName: String?
    var mode: String

    init(moduleID: String?, applicationName: String?, mode: String) {
        self.moduleID = moduleID
        self.applicationName = applicationName
        self.mode = mode
    }

    init(session: MeetingSession) {
        self.init(moduleID: session.communicationModuleID,
                  applicationName: session.capturedApplication?.displayName,
                  mode: session.mode.rawValue)
    }

    static func loadToday() async -> Self? {
        guard let sessions = try? await MeetingSessionStore.shared.loadHistory() else { return nil }
        return sessions
            .filter { Calendar.current.isDateInToday($0.startedAt) }
            .max { $0.startedAt < $1.startedAt }
            .map(Self.init(session:))
    }
}

/// State and send flow of the feedback form. `FeedbackView` renders it and forwards actions, so the
/// outcome handling and the gates below are exercised without a window.
@MainActor
final class FeedbackFormModel: ObservableObject {
    @Published var category: FeedbackCategory = .issue
    @Published var message = ""
    @Published var email = ""
    @Published var includeDetails = true
    @Published var includeProfileCode = true
    @Published var meetingPlatform: FeedbackMeetingPlatform = .notAboutMeeting
    @Published private(set) var recentMeeting: FeedbackMeetingContext?
    @Published private(set) var sending = false
    @Published var sent = false
    @Published private(set) var error: String?

    let delivery: FeedbackDelivery
    let meetingPlatforms: [FeedbackMeetingPlatformOption]
    private let session: URLSession?
    private let composeEmail: FeedbackDelivery.MailComposer
    private let loadRecentMeeting: @MainActor () async -> FeedbackMeetingContext?
    private let loadProfileCode: @MainActor () -> String?

    init(
        delivery: FeedbackDelivery? = nil,
        session: URLSession? = nil,
        meetingPlatforms: [FeedbackMeetingPlatformOption]? = nil,
        loadRecentMeeting: @escaping @MainActor () async -> FeedbackMeetingContext? = FeedbackMeetingContext.loadToday,
        loadProfileCode: @escaping @MainActor () -> String? = { FeedbackSubmission.profileCode() },
        composeEmail: @escaping FeedbackDelivery.MailComposer = FeedbackDelivery.openMailDraft
    ) {
        self.delivery = delivery ?? FeedbackDelivery.configured
        self.session = session
        self.meetingPlatforms = meetingPlatforms ?? FeedbackMeetingPlatformOption.available
        self.loadRecentMeeting = loadRecentMeeting
        self.loadProfileCode = loadProfileCode
        self.composeEmail = composeEmail
    }

    var draft: FeedbackSubmission {
        let details = [
            self.meetingDetails,
            self.includeProfileCode ? self.profileCode.map { "App profile code: \($0)" } : nil,
            self.includeDetails ? FeedbackSubmission.appDetails : nil,
        ].compactMap { $0 }
        return FeedbackSubmission(
            email: self.email,
            message: self.message,
            category: self.category,
            appDetails: details.isEmpty ? nil : details.joined(separator: "\n")
        )
    }

    var meetingDetails: String? {
        let selected: String
        switch self.meetingPlatform {
        case .notAboutMeeting: return nil
        case let .module(id): selected = self.meetingPlatforms.first { $0.id == id }.map { "\($0.name) [\(id)]" } ?? id
        case .other: selected = "other"
        }
        let detected = self.recentMeeting.map {
            "\($0.moduleID ?? "none"), app: \($0.applicationName ?? "none"), mode: \($0.mode)"
        } ?? "no recording today"
        return "Meeting platform: \(selected)\nDetected: \(detected)"
    }

    var profileCode: String? { self.loadProfileCode() }

    func prefillMeetingPlatform() async {
        guard self.recentMeeting == nil, let meeting = await self.loadRecentMeeting() else { return }
        self.recentMeeting = meeting
        guard self.meetingPlatform == .notAboutMeeting else { return }
        if let moduleID = meeting.moduleID, self.meetingPlatforms.contains(where: { $0.id == moduleID }) {
            self.meetingPlatform = .module(moduleID)
        } else {
            self.meetingPlatform = .other
        }
    }

    var canSend: Bool { self.delivery.accepts(self.draft) && !self.sending }

    /// Only the HTTPS service replies to a user, so only it asks for an address.
    var showsEmailField: Bool { if case .endpoint = self.delivery { true } else { false } }

    /// The recipient stays visible, also after a failed handoff, so the draft can be sent by hand.
    var recipient: String? { if case let .email(recipient) = self.delivery { recipient } else { nil } }

    var sendsThroughMail: Bool { self.recipient != nil }

    func submit() async {
        guard !self.sending, self.delivery.accepts(self.draft) else { return }
        let submission = self.draft
        self.sending = true
        self.error = nil
        defer { self.sending = false }
        switch await self.delivery.perform(
            submission,
            includesAppVersion: self.includeDetails,
            session: self.session,
            composeEmail: self.composeEmail
        ) {
        case .received:
            self.sent = true
            self.message = ""
            self.email = ""
        case .handedToMail:
            break
        case let .failed(message):
            self.error = message
        }
    }
}
