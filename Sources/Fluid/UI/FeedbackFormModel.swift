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
    var mode: MeetingCaptureMode

    init(moduleID: String?, mode: MeetingCaptureMode) {
        self.moduleID = moduleID
        self.mode = mode
    }

    init(session: MeetingSession) {
        self.init(moduleID: session.communicationModuleID, mode: session.mode)
    }

    static func loadToday() async -> Self? {
        guard let sessions = try? await MeetingSessionStore.shared.loadHistoryList() else { return nil }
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
    @Published var includeDetails = false
    @Published private var selectedProfileID: String?
    @Published var meetingPlatform: FeedbackMeetingPlatform = .notAboutMeeting
    @Published private(set) var recentMeeting: FeedbackMeetingContext?
    @Published private(set) var sending = false
    @Published var sent = false
    @Published private(set) var error: String?
    /// Another screen filled in the note, so the page says so until it is sent.
    @Published private(set) var showsFilledInNote = false

    let delivery: FeedbackDelivery
    let meetingPlatforms: [FeedbackMeetingPlatformOption]
    private let profile = PrivateProfileStorage.current
    private let loadProfileID: @Sendable () -> String?
    private let session: URLSession?
    private let composeEmail: FeedbackDelivery.MailComposer
    private let loadRecentMeeting: @MainActor () async -> FeedbackMeetingContext?

    init(
        delivery: FeedbackDelivery? = nil,
        session: URLSession? = nil,
        meetingPlatforms: [FeedbackMeetingPlatformOption]? = nil,
        loadRecentMeeting: @escaping @MainActor () async -> FeedbackMeetingContext? = FeedbackMeetingContext.loadToday,
        loadProfileID: @escaping @Sendable () -> String? = {
            let store = AnalyticsIdentityStore.shared
            return store.needsPurge ? nil : store.installID
        },
        composeEmail: @escaping FeedbackDelivery.MailComposer = FeedbackDelivery.openMailDraft
    ) {
        self.delivery = delivery ?? FeedbackDelivery.configured
        self.session = session
        self.meetingPlatforms = meetingPlatforms ?? FeedbackMeetingPlatformOption.available
        self.loadRecentMeeting = loadRecentMeeting
        self.loadProfileID = loadProfileID
        self.composeEmail = composeEmail
    }

    func take(_ draft: FeedbackDraft) {
        self.category = draft.category
        self.message = draft.message
        self.includeDetails = draft.includeDetails
        self.includeProfileCode = false
        self.sent = false
        self.error = nil
        self.showsFilledInNote = true
    }

    // The daily and installation identifiers are deliberately unreachable here.
    private var profileID: String? {
        guard case let .analytics(config) = self.delivery, config.isConfigured,
              PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(self.profile),
              let id = self.loadProfileID(), UUID(uuidString: id) != nil else { return nil }
        return id
    }

    var profileCode: String? { self.profileID.map { String($0.prefix(8)) } }

    // Consent is for the displayed identifier and this one message. Even an
    // off/on cycle that happens while the form is open issues a different ID.
    var includeProfileCode: Bool {
        get { self.selectedProfileID != nil && self.selectedProfileID == self.profileID }
        set { self.selectedProfileID = newValue ? self.profileID : nil }
    }

    var draft: FeedbackSubmission { self.makeDraft(profileID: self.includeProfileCode ? self.selectedProfileID : nil) }

    private func makeDraft(profileID: String?) -> FeedbackSubmission {
        let details = [
            self.meetingDetails,
            profileID.map { "App profile code: \($0.prefix(8))" },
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
        case let .module(id): selected = self.meetingPlatforms.first { $0.id == id }.map { "\($0.name) [\(id)]" } ?? "other"
        case .other: selected = "other"
        }
        var text = "Meeting platform: \(selected)"
        if self.includeDetails, let detected = self.detectedDetails { text += "\nDetected: \(detected)" }
        return text
    }

    var detectedDetails: String? {
        guard self.meetingPlatform != .notAboutMeeting, let meeting = self.recentMeeting else { return nil }
        let service = meeting.moduleID.map { id in
            self.meetingPlatforms.contains { $0.id == id } ? id : "other"
        } ?? "none"
        return "\(service), \(meeting.mode.rawValue)"
    }

    func prefillMeetingPlatform() async {
        guard self.recentMeeting == nil, let meeting = await self.loadRecentMeeting(),
              !Task.isCancelled, PrivateProfileStorage.isReadable(self.profile) else { return }
        self.recentMeeting = meeting
        guard self.meetingPlatform == .notAboutMeeting else { return }
        if let moduleID = meeting.moduleID, self.meetingPlatforms.contains(where: { $0.id == moduleID }) {
            self.meetingPlatform = .module(moduleID)
        } else {
            self.meetingPlatform = .other
        }
    }

    var canSend: Bool {
        !self.sending && PrivateProfileStorage.acceptsNewWork && PrivateProfileStorage.isReadable(self.profile)
            && self.delivery.accepts(self.draft)
    }

    /// Only the HTTPS service replies to a user, so only it asks for an address.
    var showsEmailField: Bool { if case .endpoint = self.delivery { true } else { false } }

    /// The recipient stays visible, also after a failed handoff, so the draft can be sent by hand.
    var recipient: String? { if case let .email(recipient) = self.delivery { recipient } else { nil } }

    var sendsThroughMail: Bool { self.recipient != nil }

    func submit() async {
        guard !Task.isCancelled, self.canSend else { return }
        let selectedID = self.includeProfileCode ? self.selectedProfileID : nil
        let submission = self.makeDraft(profileID: selectedID)
        self.sending = true
        self.error = nil
        defer { self.sending = false }
        let result = await self.delivery.perform(
            submission, includesAppVersion: self.includeDetails,
            isStillAllowed: { [profile, loadProfileID] in
                PrivateProfileStorage.acceptsNewWork && PrivateProfileStorage.isReadable(profile)
                    && (selectedID == nil || loadProfileID() == selectedID)
            },
            session: self.session, composeEmail: self.composeEmail
        )
        guard PrivateProfileStorage.isReadable(self.profile) else { return }
        switch result {
        case .received:
            self.sent = true
            self.message = ""
            self.email = ""
            self.includeDetails = false
            self.includeProfileCode = false
            self.showsFilledInNote = false
        case .cancelled:
            self.includeProfileCode = false
        case .handedToMail:
            break
        case let .failed(message):
            self.error = message
        }
    }
}
