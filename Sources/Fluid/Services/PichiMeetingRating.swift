import Combine
import Foundation

/// How a finished meeting turned out. The raw values are the choices of the PostHog survey, whatever the interface language.
enum PichiMeetingRating: String, Equatable {
    case good = "👍"
    case bad = "👎"
}

/// One rating as sent. It names the call service and nothing else about the meeting.
struct PichiMeetingRatingAnswer: Equatable {
    static let feedbackCategory = "meeting_rating"

    var rating: PichiMeetingRating
    /// What the person liked, or what went wrong.
    var comment: String
    var meetingApp: String
    /// Random IDs of this rating. Another try after a lost reply repeats them, so it is not a second answer.
    var eventID = UUID().uuidString.lowercased()
    var distinctID = UUID().uuidString.lowercased()

    var trimmedComment: String { self.comment.trimmingCharacters(in: .whitespacesAndNewlines) }

    var isValid: Bool { self.trimmedComment.utf16.count <= FeedbackSubmission.messageLimit }

    /// The survey's first question is the rating, the second a comment on a good one, the third a comment on a bad one.
    /// The plain feedback fields repeat the answer with the call service for the Slack destination.
    func analyticsItem(surveyID: String, appVersion: String) throws -> AnalyticsOutboxItem {
        guard self.isValid else { throw FeedbackClient.Failure.invalid }
        var properties: [String: Any] = [
            "$survey_response": self.rating.rawValue,
            "feedback_category": Self.feedbackCategory,
            "feedback_text": ["\(self.rating.rawValue) (\(self.meetingApp))", self.trimmedComment].filter { !$0.isEmpty }.joined(separator: "\n\n"),
        ]
        if !self.trimmedComment.isEmpty {
            properties[self.rating == .good ? "$survey_response_1" : "$survey_response_2"] = self.trimmedComment
        }
        return try PichiSurveyAnswer.analyticsItem(surveyID: surveyID, appVersion: appVersion, responses: properties, eventID: self.eventID, distinctID: self.distinctID)
    }

    func send(
        distribution: BrandDistribution = AppBrand.distribution,
        config: AnalyticsConfig = .fromBundle(),
        session: URLSession = AnalyticsUploadTransport.session,
        appVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    ) async throws {
        guard config.isConfigured, let surveyID = distribution.meetingRatingSurveyID else {
            throw FeedbackClient.Failure.notConfigured
        }
        try await FeedbackDelivery.post(self.analyticsItem(surveyID: surveyID, appVersion: appVersion), through: config, session: session)
    }
}

/// Which meetings may still be rated. Kept only in the app's own defaults and never uploaded.
struct PichiMeetingRatingSchedule {
    static let closedMeetingsKey = "PichiMeetingRatingClosedMeetings"
    static let maximumAge: TimeInterval = 7 * 86400
    static let rememberedMeetings = 500

    let defaults: UserDefaults
    let now: () -> Date

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
    }

    func canRate(_ session: MeetingSession) -> Bool {
        guard session.state == .completed,
              self.now().timeIntervalSince(session.endedAt ?? session.startedAt) <= Self.maximumAge else { return false }
        return !self.closedMeetings.contains(session.id.uuidString)
    }

    /// The meeting was rated or the question was dismissed.
    func close(_ id: MeetingSessionID) {
        guard !self.closedMeetings.contains(id.uuidString) else { return }
        self.defaults.set(Array((self.closedMeetings + [id.uuidString]).suffix(Self.rememberedMeetings)), forKey: Self.closedMeetingsKey)
    }

    private var closedMeetings: [String] { self.defaults.stringArray(forKey: Self.closedMeetingsKey) ?? [] }
}

/// State and send flow of the rating row. Nothing is sent until the person presses Send.
final class PichiMeetingRatingModel: ObservableObject {
    typealias Sender = @MainActor (PichiMeetingRatingAnswer) async throws -> Void
    enum Phase: Equatable { case hidden, asking, thanked }

    @Published private(set) var phase: Phase
    @Published private(set) var rating: PichiMeetingRating?
    @Published var comment = ""
    @Published private(set) var sending = false
    @Published private(set) var error: String?
    private let sessionID: MeetingSessionID
    private let meetingApp: String
    private let eventID = UUID().uuidString.lowercased()
    private let distinctID = UUID().uuidString.lowercased()
    private let schedule: PichiMeetingRatingSchedule
    private let sender: Sender
    private let log: (String) -> Void
    private let reportError: @MainActor (Error) -> Void

    init(
        session: MeetingSession,
        schedule: PichiMeetingRatingSchedule = PichiMeetingRatingSchedule(),
        isOffered: Bool? = nil,
        registeredModuleIDs: Set<String> = AnalyticsMeetingApp.registeredModuleIDs,
        sender: @escaping Sender = { try await $0.send() },
        log: @escaping (String) -> Void = { DebugLogger.shared.info($0, source: "Feedback") },
        reportError: @escaping @MainActor (Error) -> Void = { AnalyticsService.shared.recordError($0, area: .feedback) }
    ) {
        self.sessionID = session.id
        self.meetingApp = AnalyticsMeetingApp.reported(session.communicationModuleID, registered: registeredModuleIDs)
        self.schedule = schedule
        self.sender = sender
        self.log = log
        self.reportError = reportError
        self.phase = (isOffered ?? Self.distributionOffers()) && schedule.canRate(session) ? .asking : .hidden
    }

    /// Builds without PostHog, or without the survey in the distribution, never ask.
    static func distributionOffers(_ distribution: BrandDistribution = AppBrand.distribution, config: AnalyticsConfig = .fromBundle()) -> Bool {
        config.isConfigured && distribution.meetingRatingSurveyID != nil
    }

    var answer: PichiMeetingRatingAnswer? {
        self.rating.map {
            PichiMeetingRatingAnswer(
                rating: $0,
                comment: self.comment,
                meetingApp: self.meetingApp,
                eventID: self.eventID,
                distinctID: self.distinctID
            )
        }
    }

    var canSend: Bool { self.phase == .asking && !self.sending && self.answer?.isValid == true }

    func choose(_ rating: PichiMeetingRating) {
        guard self.phase == .asking, !self.sending else { return }
        self.rating = rating
        self.error = nil
    }

    /// A failure keeps the rating and the comment for another try.
    func submit() async {
        guard self.canSend, let answer = self.answer else { return }
        self.sending = true
        self.error = nil
        defer { self.sending = false }
        do {
            try await self.sender(answer)
            self.schedule.close(self.sessionID)
            self.phase = .thanked
        } catch is CancellationError {
            // A cancelled send keeps the answer without showing an error.
        } catch {
            self.log("Meeting rating delivery outcome=failed errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))")
            self.reportError(error)
            self.error = error.localizedDescription
        }
    }

    func dismiss() {
        guard self.phase == .asking, !self.sending else { return }
        self.schedule.close(self.sessionID)
        self.phase = .hidden
    }
}
