import Combine
import Foundation

/// The two short questions the app may ask on its own: how likely a person is to recommend the app
/// (NPS), and what they were doing when the app last closed unexpectedly. Each answers a PostHog API
/// survey named by the signed distribution, and is sent only when the person presses Send.
enum PichiSurveyPrompt: String, Equatable {
    case nps
    case crash

    /// The PostHog API survey this prompt answers in the distribution, if it names one.
    func surveyID(in distribution: BrandDistribution) -> String? {
        switch self {
        case .nps: distribution.npsSurveyID
        case .crash: distribution.crashSurveyID
        }
    }
}

/// What a person wrote in a survey prompt.
struct PichiSurveyAnswer: Equatable {
    var prompt: PichiSurveyPrompt
    /// The NPS score from 0 to 10. The crash question has none.
    var score: Int?
    /// The optional reason for the NPS score, or what the person was doing before the crash.
    var text: String

    var trimmedText: String { self.text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// NPS needs a score and the crash question needs a description; both keep the feedback form's length limit.
    var isValid: Bool {
        guard self.text.utf16.count <= FeedbackSubmission.messageLimit else { return false }
        switch self.prompt {
        case .nps: return self.score.map { (0...10).contains($0) } ?? false
        case .crash: return !self.trimmedText.isEmpty
        }
    }

    /// One `survey sent` answer in PostHog's legacy index format: the NPS score (as text, "0" to "10") is the
    /// first response and its reason the second; the crash description is the only response. Each answer gets
    /// a new random ID, as a Feedback form message does, so it cannot be joined to a profile or installation.
    func analyticsItem(surveyID: String, appVersion: String) throws -> AnalyticsOutboxItem {
        guard self.isValid else { throw FeedbackClient.Failure.invalid }
        var responses: [String: Any] = [:]
        switch self.prompt {
        case .nps:
            responses["$survey_response"] = String(self.score ?? 0)
            if !self.trimmedText.isEmpty { responses["$survey_response_1"] = self.trimmedText }
        case .crash:
            responses["$survey_response"] = self.trimmedText
        }
        return try Self.analyticsItem(surveyID: surveyID, appVersion: appVersion, responses: responses)
    }

    /// The `survey sent` event shared by every in-app survey, with the given responses.
    static func analyticsItem(
        surveyID: String,
        appVersion: String,
        responses: [String: Any],
        eventID: String = UUID().uuidString.lowercased(),
        distinctID: String = UUID().uuidString.lowercased()
    ) throws -> AnalyticsOutboxItem {
        let properties: [String: Any] = [
            "distinct_id": distinctID,
            "platform": "macos",
            "$os": "macOS",
            "app_version": appVersion,
            "$survey_id": surveyID,
            "$survey_submission_id": eventID,
            "$survey_completed": true,
        ].merging(responses) { _, response in response }
        let payload: [String: Any] = ["uuid": eventID, "event": AnalyticsEvent.surveySent.rawValue, "properties": properties]
        return AnalyticsOutboxItem(id: eventID, payload: try JSONSerialization.data(withJSONObject: payload))
    }

    /// Sends the answer through the Feedback form's PostHog path. Builds without analytics or without the
    /// survey never show the prompt, and fail here as not configured.
    func send(
        distribution: BrandDistribution = AppBrand.distribution,
        config: AnalyticsConfig = .fromBundle(),
        session: URLSession = AnalyticsUploadTransport.session,
        appVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    ) async throws {
        guard config.isConfigured, let surveyID = self.prompt.surveyID(in: distribution) else {
            throw FeedbackClient.Failure.notConfigured
        }
        try await FeedbackDelivery.post(self.analyticsItem(surveyID: surveyID, appVersion: appVersion), through: config, session: session)
    }
}

/// When the NPS question may be asked. Kept only in the app's own defaults and never uploaded.
///
/// There is no stored install date, so the 7-day clock starts on the first launch with this feature.
/// Completed dictations and completed meeting recordings count together, whatever the analytics choice.
struct PichiSurveySchedule {
    static let clockStartKey = "PichiSurveyClockStart"
    static let recordingCountKey = "PichiSurveyRecordingCount"
    static let npsShownKey = "PichiSurveyNPSShownAt"
    static let crashIdentitiesKey = "PichiSurveyCrashIdentities"
    static let minimumDays = 7
    static let minimumRecordings = 5
    static let repeatDays = 180
    /// Remembered crash reports, enough to recognize the ones MetricKit hands over again.
    static let rememberedCrashes = 50

    let defaults: UserDefaults
    let now: () -> Date

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
    }

    var clockStart: Date? { self.defaults.object(forKey: Self.clockStartKey) as? Date }
    var recordingCount: Int { self.defaults.integer(forKey: Self.recordingCountKey) }
    var npsShownAt: Date? { self.defaults.object(forKey: Self.npsShownKey) as? Date }

    /// Starts the clock unless it is running. Returns true when it started now.
    @discardableResult
    func startClockIfNeeded() -> Bool {
        guard self.clockStart == nil else { return false }
        self.defaults.set(self.now(), forKey: Self.clockStartKey)
        return true
    }

    func recordCompletedRecording() {
        self.startClockIfNeeded()
        self.defaults.set(self.recordingCount + 1, forKey: Self.recordingCountKey)
    }

    /// A meeting recording counts when the person stopped it and capture ended normally.
    func noteMeetingActivity(_ report: MeetingActivityReport) {
        if case .recordingFinished(_, .stopped, _) = report { self.recordCompletedRecording() }
    }

    /// At least 7 days on the clock and at least 5 recordings, and no NPS question in the last 180 days.
    var isNPSDue: Bool {
        guard let clockStart, self.recordingCount >= Self.minimumRecordings,
              self.now() >= clockStart.addingTimeInterval(Self.days(Self.minimumDays)) else { return false }
        guard let shown = self.npsShownAt else { return true }
        return self.now() >= shown.addingTimeInterval(Self.days(Self.repeatDays))
    }

    func markNPSShown() { self.defaults.set(self.now(), forKey: Self.npsShownKey) }

    /// Puts back the time NPS was last shown before a showing that did not count.
    func restoreNPSShown(_ date: Date?) {
        if let date { self.defaults.set(date, forKey: Self.npsShownKey) } else { self.defaults.removeObject(forKey: Self.npsShownKey) }
    }

    /// Remembers a stored crash report. Returns false for one already remembered.
    func rememberCrash(_ identity: String) -> Bool {
        var known = self.defaults.stringArray(forKey: Self.crashIdentitiesKey) ?? []
        guard !known.contains(identity) else { return false }
        known.append(identity)
        self.defaults.set(Array(known.suffix(Self.rememberedCrashes)), forKey: Self.crashIdentitiesKey)
        return true
    }

    private static func days(_ count: Int) -> TimeInterval { TimeInterval(count) * 86400 }
}

/// Decides which prompt, if any, this launch may show: at most one per launch, the crash question first.
final class PichiSurveyCoordinator: ObservableObject {
    static let shared = PichiSurveyCoordinator()
    /// NPS waits this long after launch, so a crash report MetricKit hands over at launch is asked about instead.
    static let npsLaunchDelay: TimeInterval = 60

    /// A crash stored on this launch that has not been asked about yet.
    @Published private(set) var pendingCrash = false
    private(set) var askedThisLaunch = false
    /// The prompt shown on this launch, with the NPS time it replaced, until it is answered or dismissed.
    private var shown: (prompt: PichiSurveyPrompt, previousNPSShownAt: Date?)?
    private var crashSeenThisLaunch = false
    /// On the launch that starts the clock, MetricKit can hand over crashes from before this feature existed.
    private var remembersCrashesQuietly = false
    let schedule: PichiSurveySchedule
    /// How long NPS waits after launch: `npsLaunchDelay` in the app, shorter in tests.
    let launchDelay: TimeInterval
    private let launchedAt: Date
    private let isOffered: @MainActor (PichiSurveyPrompt) -> Bool

    init(
        schedule: PichiSurveySchedule = PichiSurveySchedule(),
        launchDelay: TimeInterval = PichiSurveyCoordinator.npsLaunchDelay,
        isOffered: @escaping @MainActor (PichiSurveyPrompt) -> Bool = PichiSurveyCoordinator.distributionOffers
    ) {
        self.schedule = schedule
        self.launchDelay = launchDelay
        self.launchedAt = schedule.now()
        self.isOffered = isOffered
    }

    /// Builds without PostHog, or without the survey in the distribution, never show the prompt.
    static func distributionOffers(_ prompt: PichiSurveyPrompt) -> Bool {
        AnalyticsConfig.fromBundle().isConfigured && prompt.surveyID(in: AppBrand.distribution) != nil
    }

    /// Called once at launch: starts the 7-day clock on the first launch with this feature.
    func start() {
        if self.schedule.startClockIfNeeded() { self.remembersCrashesQuietly = true }
    }

    /// A crash report was stored. A new one is asked about once; NPS then waits for another launch.
    func crashReportStored(identity: String) {
        guard self.schedule.rememberCrash(identity), !self.remembersCrashesQuietly else { return }
        self.crashSeenThisLaunch = true
        if !self.askedThisLaunch { self.pendingCrash = true }
    }

    /// The prompt that may be shown now, if any.
    func nextPrompt() -> PichiSurveyPrompt? {
        guard !self.askedThisLaunch else { return nil }
        if self.pendingCrash { return self.isOffered(.crash) ? .crash : nil }
        guard !self.crashSeenThisLaunch,
              self.schedule.now() >= self.launchedAt.addingTimeInterval(self.launchDelay),
              self.schedule.isNPSDue, self.isOffered(.nps) else { return nil }
        return .nps
    }

    /// When a due NPS question stops waiting for the launch delay, if it is still waiting for it now.
    var npsLaunchDelayEnds: Date? {
        let end = self.launchedAt.addingTimeInterval(self.launchDelay)
        guard !self.askedThisLaunch, !self.crashSeenThisLaunch, self.schedule.now() < end,
              self.schedule.isNPSDue, self.isOffered(.nps) else { return nil }
        return end
    }

    /// The prompt became visible. Answered or dismissed, NPS is not asked again for 180 days.
    func didShow(_ prompt: PichiSurveyPrompt) {
        self.shown = (prompt: prompt, previousNPSShownAt: self.schedule.npsShownAt)
        self.askedThisLaunch = true
        self.pendingCrash = false
        if prompt == .nps { self.schedule.markNPSShown() }
    }

    /// The shown prompt closed without sending because a recording or processing started before the person
    /// answered or dismissed it. That does not count as asking: the question returns at the next free moment
    /// of this launch (a crash seen meanwhile is asked about instead of NPS), and NPS keeps its earlier wait.
    func didInterrupt(_ prompt: PichiSurveyPrompt) {
        guard let shown = self.shown, shown.prompt == prompt else { return }
        self.shown = nil
        self.askedThisLaunch = false
        if prompt == .nps { self.schedule.restoreNPSShown(shown.previousNPSShownAt) }
        self.pendingCrash = prompt == .crash || self.crashSeenThisLaunch
    }
}
