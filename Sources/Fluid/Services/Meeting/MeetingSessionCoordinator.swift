import Combine
import CoreMedia
import Darwin
import Foundation

enum MeetingCoordinatorState: Equatable {
    case idle
    case preparing(MeetingSessionID)
    case recording(MeetingSessionID)
    case recordingDegraded(MeetingSessionID)
    case stopping(MeetingSessionID)
    case processing(MeetingSessionID, MeetingProcessingStage)
    case completed(MeetingSessionID)
    case interrupted(MeetingSessionID)
    case failed(MeetingSessionID?, MeetingSessionFailure)
}

private extension MeetingCoordinatorState {
    /// From the start of a recording until its transcription has ended.
    var holdsRecording: Bool {
        switch self {
        case .preparing, .recording, .recordingDegraded, .stopping, .processing: return true
        case .idle, .completed, .interrupted, .failed: return false
        }
    }
}

struct MeetingAudioActivityLease: Equatable {
    var id: UUID
}

@MainActor
protocol MeetingAudioActivityArbitrating: AnyObject {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease
    func release(_ lease: MeetingAudioActivityLease) async
}

/// Matches ASRService's exclusive-activity lease API so the arbiter can depend on a protocol
/// instead of the concrete service (enables fakes in arbiter tests).
@MainActor
protocol ASRActivityLeasing: AnyObject {
    func acquireExclusiveActivity(_ activity: ASRExclusiveActivity) throws -> ASRActivityLease
    func acquireForegroundActivity(_ activity: ASRExclusiveActivity) async throws -> ASRActivityLease
    func releaseExclusiveActivity(_ lease: ASRActivityLease)
    func prepareMeetingAudioHandoff(_ lease: ASRActivityLease) async throws
    func completeMeetingAudioHandback(_ lease: ASRActivityLease) async
}

extension ASRActivityLeasing {
    func acquireForegroundActivity(_ activity: ASRExclusiveActivity) async throws -> ASRActivityLease {
        try Task.checkCancellation()
        return try self.acquireExclusiveActivity(activity)
    }
}

@MainActor
final class AudioActivityArbiter: MeetingAudioActivityArbitrating {
    private let asrServiceProvider: @MainActor () throws -> any ASRActivityLeasing
    private var meetingLease: MeetingAudioActivityLease?
    private var sharedActivityLease: ASRActivityLease?
    private weak var activeASRService: (any ASRActivityLeasing)?
    private var releaseTask: Task<Void, Never>?
    private var releaseTaskLease: MeetingAudioActivityLease?
    private let isSummaryRunning: @MainActor () -> Bool

    #if os(macOS)
    init(
        asrServiceProvider: @escaping @MainActor () throws -> any ASRActivityLeasing,
        isSummaryRunning: @escaping @MainActor () -> Bool = { MeetingSummaryActivityCoordinator.shared.isSummarizing }
    ) {
        self.asrServiceProvider = asrServiceProvider
        self.isSummaryRunning = isSummaryRunning
    }
    #else
    /// Pichi: the mobile app shares this file but has no on-device meeting summaries to wait for.
    init(asrServiceProvider: @escaping @MainActor () throws -> any ASRActivityLeasing) {
        self.asrServiceProvider = asrServiceProvider
        self.isSummaryRunning = { false }
    }
    #endif

    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
        guard self.meetingLease == nil else { throw MeetingCoordinatorError.recordingAlreadyActive }
        // A summary holds model residency, which this meeting's processing will need.
        guard !self.isSummaryRunning() else { throw MeetingCoordinatorError.summaryInProgress }
        let asrService = try self.asrServiceProvider()
        let sharedLease = try await asrService.acquireForegroundActivity(.meeting)
        let lease = MeetingAudioActivityLease(id: UUID())
        self.activeASRService = asrService
        self.sharedActivityLease = sharedLease
        self.meetingLease = lease
        do {
            try await asrService.prepareMeetingAudioHandoff(sharedLease)
            try Task.checkCancellation()
            guard self.meetingLease == lease,
                  self.sharedActivityLease == sharedLease
            else { throw CancellationError() }
            return lease
        } catch {
            if self.meetingLease == lease, self.sharedActivityLease == sharedLease {
                // Rollback retains the ASR lease until every partially-started handoff
                // operation is drained; only then can dictation or another meeting enter.
                await asrService.completeMeetingAudioHandback(sharedLease)
                self.activeASRService = nil
                self.sharedActivityLease = nil
                self.meetingLease = nil
            }
            throw error
        }
    }

    func release(_ lease: MeetingAudioActivityLease) async {
        if self.releaseTaskLease == lease, let releaseTask = self.releaseTask {
            await releaseTask.value
            return
        }
        guard self.meetingLease == lease else { return }
        let sharedActivityLease = self.sharedActivityLease
        let asrService = self.activeASRService
        let releaseTask = Task { @MainActor in
            // Pichi: models unloaded for the meeting load again after its result, before dictation.
            await (asrService as? any MeetingASRServicing)?.idleModelResidency?.joinRestoration()
            if let sharedActivityLease {
                await asrService?.completeMeetingAudioHandback(sharedActivityLease)
            }
        }
        self.releaseTaskLease = lease
        self.releaseTask = releaseTask
        await releaseTask.value
        guard self.releaseTaskLease == lease else { return }
        if self.meetingLease == lease, self.sharedActivityLease == sharedActivityLease {
            self.activeASRService = nil
            self.sharedActivityLease = nil
            self.meetingLease = nil
        }
        self.releaseTask = nil
        self.releaseTaskLease = nil
    }
}

/// How loud each track is now. Only the meters observe it: it changes several times a second for a whole meeting.
@MainActor
final class MeetingTrackLevels: ObservableObject {
    @Published fileprivate(set) var values: [MeetingAudioTrackKind: Float] = [:]
}

@MainActor
// swiftlint:disable:next type_body_length
final class MeetingSessionCoordinator: ObservableObject {
    /// Pichi: lets the caller of one start learn that its microphone records before the start
    /// returns. A task local, so another start never answers for it.
    @TaskLocal static var captureStarted: (@MainActor @Sendable (MeetingSessionID) -> Void)?
    /// Pichi: an app's link has one recording transcribed. Another one, offered to the person after it was
    /// cut off, only makes way for it: nobody has dismissed that offer, so its sound stays protected.
    @TaskLocal static var keepsDisplacedOffer = false
    @Published private(set) var state: MeetingCoordinatorState = .idle {
        didSet {
            if !self.isRecording, let lookup = self.calendarMatchTask {
                self.calendarMatchTask = nil
                lookup.cancel()
                self.calendarChoices = []
            }
            // Pichi: however a recording ends, it joins those waiting for an address, and a lookup
            // that its start interrupted goes on.
            if oldValue.holdsRecording, !self.state.holdsRecording { self.addressBackfill?.add(self.currentSession) }
            #if os(iOS)
            // The cleanup put off for a recording runs once the coordinator rests again.
            switch self.state {
            case .idle, .completed, .interrupted, .failed:
                if self.sweepSkippedForStart {
                    Task { @MainActor [weak self] in await self?.runSkippedSweep() }
                }
            case .preparing, .recording, .recordingDegraded, .stopping, .processing:
                break
            }
            #endif
        }
    }
    private var addressBackfill: MeetingLocationAddressBackfill?
    /// Pichi: only where new recordings are kept compact, which is iPhone and iPad.
    private var audioCompaction: MeetingAudioCompaction?
    @Published private(set) var activeSession: MeetingSession?
    @Published private(set) var latestCompletedSession: MeetingSession?
    /// Grows with every recording that starts. A page out of its window misses the states in between, but not this.
    private(set) var recordingsBegun = 0
    /// Always the newest health. It does not announce itself: a changed status, detail or loss counter arrives
    /// together with `activeSession`, and the meters observe `trackLevels`.
    private(set) var trackHealth: [MeetingAudioTrackKind: MeetingTrackHealth] = [:] {
        didSet {
            let levels = self.trackHealth.mapValues(\.level)
            if levels != self.trackLevels.values { self.trackLevels.values = levels }
        }
    }
    let trackLevels = MeetingTrackLevels()
    #if os(macOS)
    @Published private(set) var microphoneMuteState: MeetingMicrophoneMuteState = .notApplicable
    @Published private(set) var isMicrophoneControlPending = false
    /// Binding remains a historical fact. The live warning needs a recent
    /// reading from the selected call and never changes microphone admission.
    @Published private var callMicrophoneConfirmed = false
    var isWaitingForCallMicrophone: Bool {
        self.isRecording && self.recordingMute.followsCallMicrophone && !self.callMicrophoneConfirmed
    }

    /// Used by both native microphone buttons. The capture owner applies admission before
    /// publishing state; a retired view cannot change the next recording's local intent.
    func toggleMicrophoneRecording(expectedSessionID: MeetingSessionID?) async {
        guard !self.isMicrophoneControlPending, self.isRecording,
              let session = self.activeSession, session.id == expectedSessionID,
              session.mode.capturesComputerAudio else { return }
        self.isMicrophoneControlPending = true
        defer { self.isMicrophoneControlPending = false }
        do {
            try await self.capture.setMicrophoneManuallyMuted(self.microphoneMuteState != .manuallyMuted, sessionID: session.id)
        } catch {
            self.logFailure(.microphoneToggle, error)
        }
    }
    #endif
    #if os(macOS)
    let finalLiveTranscript = PassthroughSubject<(MeetingSessionID, MeetingLiveTranscriptSnapshot), Never>()
    #endif
    @Published private(set) var liveTranscript: MeetingLiveTranscriptSnapshot = .empty {
        willSet { self.isPublishingLiveText = true }
        didSet {
            self.isPublishingLiveText = false
            // Every caption route ends here, so the end-of-meeting question hears speech on all of them.
            if self.liveTranscript.hasNewWords(since: oldValue) { self.lastLiveSpeechAt = Date() }
        }
    }
    @Published private(set) var pendingSpeech: MeetingPendingSpeechSnapshot = .empty {
        willSet { self.isPublishingLiveText = true }
        didSet { self.isPublishingLiveText = false }
    }
    private var isPublishingLiveText = false
    /// The changes that matter outside the meeting page. Words and waves of a running recording change several
    /// times a second and belong to the page and the captions, which observe this coordinator themselves.
    var changesOutsideLiveText: AnyPublisher<Void, Never> {
        self.objectWillChange.filter { [weak self] in self?.isPublishingLiveText != true }.eraseToAnyPublisher()
    }
    /// Advances when a retention sweep commits an audio deletion. History projections reload on
    /// it instead of running their own sweep; healing alone changes no stored manifest.
    @Published private(set) var retentionSweepRevision = 0
    @Published private(set) var calendarChoices: [MeetingCalendarEvent] = []
    private var calendarMatchTask: Task<Void, Never>?

    func removeUnavailableCalendarChoices() {
        let available = self.calendarChoices.filter { self.calendarProvider.acceptsRecordingEvent($0) }
        if available != self.calendarChoices { self.calendarChoices = available }
    }
    #if os(macOS)
    @Published private(set) var isPauseRequested = false
    #endif
    /// Meetings whose title the user asked for and is still being made.
    @Published private(set) var titlesBeingGenerated: Set<MeetingSessionID> = []
    /// A saved meeting whose title the transcript just named, for lists that cache saved meetings.
    let generatedTitleSaved = PassthroughSubject<MeetingSession, Never>()
    /// Manual deletion can affect a past recording open in another window. Sweeps still signal once per batch.
    let audioDeletionSaved = PassthroughSubject<MeetingSession, Never>()
    /// When live captions last heard words in the current recording. Nil without live captions.
    private(set) var lastLiveSpeechAt: Date?

    /// Sustained application-audio silence, in seconds, before the silence watchdog degrades the session.
    private static let silenceWatchdogThresholdSeconds: TimeInterval = 90
    /// How recently the microphone track must have had activity for the watchdog to treat it as "the
    /// user is talking into a silent meeting" rather than "nobody is in the meeting".
    private static let microphoneRecentActivityThresholdSeconds: TimeInterval = 15
    private static let sessionHealthInterval: TimeInterval = 5

    private let store: any MeetingSessionStoring
    private let capture: any MeetingCaptureControlling
    private let processing: any MeetingProcessingControlling
    private let audioArbiter: any MeetingAudioActivityArbitrating
    private let settings: SettingsStore
    private let locationResolver: (any MeetingLocationResolving)?
    private var locationTask: Task<Void, Never>?
    private var locationPreferenceObserver: AnyCancellable?
    private let defaultConfigurationResolver: (@MainActor (MeetingCaptureMode, String) async throws -> MeetingCaptureConfiguration)?
    #if os(macOS)
    /// Source discovery for `defaultConfiguration`; tests substitute ScreenCaptureKit and Core Audio.
    private let availableApplications: @Sendable () async throws -> [MeetingApplicationIdentity]
    private let defaultMicrophone: @Sendable (String?) async throws -> MeetingMicrophoneIdentity
    #endif
    private let redactorProvider: @MainActor () throws -> (any TranscriptTextRedacting)?
    private let preferredMicrophoneUID: @MainActor () -> String?

    private enum DegradeReason { case silence, sourceLoss, startupWriterFailure, metadata, sticky }

    private var degradeReason: DegradeReason?
    /// iPhone and iPad transcribe what a lost microphone left behind without waiting for Retry.
    var transcribesAfterUnexpectedStop = false
    private var silenceWatchdogActive = false
    private var activityLease: MeetingAudioActivityLease?
    /// Reservation held from the public start entry point through every async start step.
    /// This closes the preflight/lease window where two starts could otherwise pass guards.
    private var startReservation: UUID? {
        willSet { if (newValue != nil) != (self.startReservation != nil) { self.objectWillChange.send() } }
        didSet {
            guard self.startReservation != nil else { return }
            self.addressBackfill?.interrupt()
            self.audioCompaction?.interrupt()
        }
    }
    /// Pichi: starts asked for and not finished, including their wait for the last recording.
    private var requestedStarts = 0
    private var sweepSkippedForStart = false
    /// Pichi: where the time of the start under way goes, for one line of the log on iOS.
    private var startTiming: (began: ContinuousClock.Instant, steps: [String])?

    private var liveTranscriptionCoordinator: MeetingLiveTranscriptionCoordinator?
    private var liveTranscriptionTeardownTask: Task<Void, Never>?
    private let livePrivacyPublication = MeetingLivePrivacyPublication()
    private var lastLiveSourceRevision: UInt64 = 0
    private var startupTrackHealth: [MeetingAudioTrackID: MeetingTrackHealth] = [:]
    private var startupWriterFailures: Set<MeetingAudioTrackID?> = []
    private var pendingSpeechCapture: MeetingPendingSpeechCapture?
    private var pendingSpeechTeardownTask: (id: UUID, task: Task<Void, Never>)?
    private let speechActivityModel: MeetingCaptureSpeechActivityWorker.Factory?
    private let prepareSpeechActivity: @MainActor () async throws -> Void
    private var pendingSpeechDiagnosticID: UUID?
    private var captureGeneration: UUID? {
        didSet {
            if self.captureGeneration != oldValue {
                self.locationTask?.cancel()
                self.logPendingSpeechState("generation_reset")
                self.lastLiveSourceRevision = 0
                if let pending = self.pendingSpeechCapture {
                    pending.stop()
                    self.schedulePendingSpeechTeardown { await pending.stopAndWait() }
                }
                self.pendingSpeechCapture = nil
                self.pendingSpeech = .empty
                self.pendingSpeechDiagnosticID = nil
            }
        }
    }
    /// Capture events may be invalidated before a joined stop; its durable text drain still owns
    /// this token until recognition/privacy finalization and terminal persistence have completed.
    private var memoryCheckpointGeneration: UUID?
    private var retainedPCMDelivery: MeetingProtectedPCMDelivery?
    private var retainedPCMProjection: Task<Void, Never>?
    private var retainedPCMDisplayDirty = false
    private var retainedPCMPartials: [MeetingLiveSpeaker: MeetingLivePartial] = [:]
    private var endedPCMSources: Set<MeetingLiveSpeaker> = []
    private var retainedPCMAcknowledgements: [MeetingLiveSpeaker: PCMDisplayAcknowledgement] = [:]
    /// The recording whose live recognition shed an interval and kept running.
    private var liveAudioShedSessionID: MeetingSessionID?

    private struct PCMDisplayAcknowledgement {
        var throughSample: Int?
        var intervals: [Range<TimeInterval>] = []

        mutating func append(_ batch: MeetingPCMTranscriptBatch) {
            if let through = batch.protectedSourceThroughSample { self.throughSample = max(self.throughSample ?? 0, through) }
            for interval in batch.protectedSourceIntervals {
                if let last = self.intervals.last, interval.lowerBound >= last.lowerBound, interval.lowerBound <= last.upperBound {
                    self.intervals[self.intervals.count - 1] = last.lowerBound..<max(last.upperBound, interval.upperBound)
                } else {
                    self.intervals.append(interval)
                }
            }
            // These ranges only retire waveform annotations. The saved transcript and
            // audio remain authoritative if a stalled presenter misses older annotations.
            if self.intervals.count > 1024 { self.intervals.removeFirst(self.intervals.count - 1024) }
        }
    }
    private var operationGeneration: UUID?
    private var stopRequestedAt: (sessionID: MeetingSessionID, date: Date, hostTime: UInt64)?
    /// A joined capture can outlive the processing generation during termination. Retain
    /// only its immutable physical facts, never an older transcript/session snapshot.
    private var captureStopHandoff: (sessionID: MeetingSessionID, generation: UUID,
        result: MeetingCaptureStopResult?, failure: MeetingSessionFailure?)?

    private var stopTask: Task<MeetingSession, Error>? {
        willSet { if (newValue == nil) != (self.stopTask == nil) { self.objectWillChange.send() } }
    }

    private var interruptionTask: Task<Void, Never>? {
        willSet { if (newValue == nil) != (self.interruptionTask == nil) { self.objectWillChange.send() } }
    }

    private var terminationTask: Task<Void, Never>?
    private var retryTask: Task<MeetingSession, Error>? {
        willSet { if (newValue == nil) != (self.retryTask == nil) { self.objectWillChange.send() } }
    }

    private let persistence: MeetingSessionPersistenceQueue
    private var restoreTask: Task<Void, Never>?
    private var retainedResultRetries: [MeetingRetainedResultRetry] = []
    private var retiringRecovery = false
    private var isDeleting = false {
        willSet { if newValue != self.isDeleting { self.objectWillChange.send() } }
    }

    private var isMutatingSession = false {
        willSet { if newValue != self.isMutatingSession { self.objectWillChange.send() } }
    }

    /// A title set while Stop or a retry owns the meeting's working copy. Each of their writes
    /// carries it; one that none of them wrote is saved once they release the meeting.
    private var pipelineTitleEdit: (sessionID: MeetingSessionID, title: String, isSaved: Bool)?
    /// A refused title is still visible on the just-finished recording. Keep its identity
    /// only. A later sweep may retry that edit, never replace newer content with the slot.
    private var refusedPipelineTitleID: MeetingSessionID?
    /// The meeting each pipeline writes, from admission until its handback returns.
    private var stopSessionID: MeetingSessionID?
    private var retrySessionID: MeetingSessionID?
    private var passAfterUnexpectedStop: (sessionID: MeetingSessionID, task: Task<Void, Never>)?
    private var mutationGateWaiters: [CheckedContinuation<Void, Never>] = []
    /// A pipeline write is on its way to disk. Edits made meanwhile are carried by that write's own
    /// loop; an older snapshot queued now would land after the newer transcript.
    private var isWritingPipelineCopy = false

    /// Transcriptions that made room for a live recording and continue by themselves afterwards.
    @Published private(set) var waitingProcessing = MeetingWaitingProcessing()
    /// The transcription that continued without anybody asking, so the page does not switch to it.
    @Published private(set) var resumedProcessing: MeetingWaitingProcessing.Resumed?
    private var resumeTask: Task<Void, Never>?
    private var isYieldingProcessing = false {
        willSet { if newValue != self.isYieldingProcessing { self.objectWillChange.send() } }
    }
    private var isHandingBackAudio = false
    /// What the running pipeline would need to continue later.
    private var pipelineRun: (languageCode: String?, reusesLiveText: Bool)?
    /// A streaming meeting is usually seconds from done and restarting it repeats all its
    /// recognition, so a new recording gives it this long to finish first.
    var liveTextFinishGrace: Duration = .seconds(2)
    var waitingProcessingRetryDelay: Duration = .seconds(5)
    /// iPhone and iPad show a meeting by its own saved state, so a transcription that failed leaves the active
    /// slot as soon as the queue moves: the next Start would otherwise dismiss a failure nobody saw, retention
    /// would delete its audio, and the meetings behind it would wait for good. The Mac page shows the failure
    /// first and sets it aside when it is left.
    var setsAsideFailures: Bool = {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }()

    private var sweepPending = false
    private var isReadingRetentionSessions = false
    private var retentionReadWaiters: [CheckedContinuation<Void, Never>] = []
    private var retentionTimerTask: Task<Void, Never>?

    /// Only fields changed by participant reassignment, retained once per selected member.
    /// A batch is one transaction and one undo entry without copying transcript text or audio.
    private struct SpeakerAssignmentCorrection {
        let segmentID: MeetingTranscriptSegmentID
        let previousSpeakerID: SessionSpeakerID?
        let previousOverlap: MeetingTranscriptOverlap
        let previousAttributionState: MeetingTranscriptAttributionState?
        let previousSpeakerAttribution: MeetingTranscriptSpeakerAttribution?
        let previousLegacyInference: MeetingSpeakerAttributionInference?
        let previousUserSpeakerAssigned: Bool?
        let previousRevision: Int

        init(_ segment: MeetingTranscriptSegment) {
            self.segmentID = segment.id
            self.previousSpeakerID = segment.speakerID
            self.previousOverlap = segment.overlap
            self.previousAttributionState = segment.attributionState
            self.previousSpeakerAttribution = segment.speakerAttribution
            self.previousLegacyInference = segment.speakerAttributionInference
            self.previousUserSpeakerAssigned = segment.isUserSpeakerAssigned
            self.previousRevision = segment.revision
        }
    }

    /// How a row read before its words changed.
    private struct RowWords {
        let segmentID: MeetingTranscriptSegmentID
        let previousText: ReadableText
        let previousHeardText: String?
        let previousPrivacyReplacement: Bool?

        init(_ segment: MeetingTranscriptSegment) {
            self.segmentID = segment.id
            self.previousText = segment.$text
            self.previousHeardText = segment.heardText
            self.previousPrivacyReplacement = segment.containsPrivacyReplacement
        }
    }

    private enum TranscriptCorrection {
        case editText(
            segmentID: MeetingTranscriptSegmentID,
            previousText: ReadableText,
            previousOriginalText: String?,
            previousHeardText: String?,
            previousUserTextEdited: Bool?,
            previousPrivacyReplacement: Bool?,
            previousRevision: Int
        )
        case editTexts(previous: [MeetingTranscriptSegment])
        case rename(speakerID: SessionSpeakerID, previousName: String, previousGeneratedNumber: Int?, previousCustomDisplayName: Bool?)
        case reassign([SpeakerAssignmentCorrection])
        case localUserRole([(speakerID: SessionSpeakerID, previousIsLocalUser: Bool,
                             previousName: String, previousGeneratedNumber: Int?, previousCustomDisplayName: Bool?,
                             previousIdentityIsProvisional: Bool?)])
        case nameUnknown(
            segmentID: MeetingTranscriptSegmentID,
            createdSpeakerID: SessionSpeakerID,
            previousOverlap: MeetingTranscriptOverlap,
            previousAttributionState: MeetingTranscriptAttributionState?,
            previousSpeakerAttribution: MeetingTranscriptSpeakerAttribution?,
            previousLegacyInference: MeetingSpeakerAttributionInference?,
            previousUserSpeakerAssigned: Bool?,
            previousRevision: Int
        )
        case nameUnknowns(previous: [MeetingTranscriptSegment], createdSpeakerID: SessionSpeakerID)
        case merge(
            sourceID: SessionSpeakerID,
            targetID: SessionSpeakerID,
            movedSegments: [(id: MeetingTranscriptSegmentID, previousRevision: Int, previousSpeakerAttribution: MeetingTranscriptSpeakerAttribution?, previousLegacyInference: MeetingSpeakerAttributionInference?, previousUserSpeakerAssigned: Bool?)]
        )
        case renameBatch([(speakerID: SessionSpeakerID, previousName: String, previousGeneratedNumber: Int?, previousCustomDisplayName: Bool?)])

        case speakerEdits(previousSpeakers: [MeetingSessionSpeaker], assignments: [SpeakerAssignmentCorrection])
        case words([RowWords])

        /// The rows a word correction changed. Nil means the whole transcript is checked again.
        var correctedWordRows: Set<MeetingTranscriptSegmentID>? {
            guard case let .words(rows) = self else { return nil }
            return Set(rows.map(\.segmentID))
        }

        /// Cleanup may hide more than the corrected rows. The same undo returns those as well.
        func including(rowsHiddenBetween before: MeetingSession, and after: MeetingSession) -> Self {
            guard case let .words(rows) = self, let corrected = self.correctedWordRows else { return self }
            return .words(rows + zip(before.transcriptSegments, after.transcriptSegments).compactMap { row, checked in
                row.text == checked.text || corrected.contains(row.id) ? nil : RowWords(row)
            })
        }

        var requiresTranscriptPrivacyPublication: Bool {
            switch self {
            case .editText, .words: return true
            case .rename, .renameBatch, .reassign, .localUserRole, .nameUnknown, .merge, .speakerEdits: return false
            case .editTexts: return true
            case .nameUnknowns: return false
            }
        }
    }

    private struct OwnedTranscriptCorrection {
        let id = UUID()
        let ownership: MeetingProfileOwnership?
        let correction: TranscriptCorrection
    }

    private var correctionUndoStacks: [MeetingSessionID: [OwnedTranscriptCorrection]] = [:]
    private let prepareRecordingDependencies: @MainActor (Set<MeetingDiarizationDependency>) async throws -> Void
    private let prepareRegisteredSpeakerResources: @MainActor (MeetingFinalProcessingConfiguration) async throws -> Void
    private let validateRecordingModels: @MainActor () async throws -> Void
    private let validateFrozenRecordingConfiguration: @MainActor (MeetingFinalProcessingConfiguration) throws -> Void
    private let registeredModelsExistOnDisk: @MainActor (String) -> Bool?
    private let processingLogger: @MainActor (String) -> Void
    private let failureReporter: @MainActor (MeetingFailureOperation, Error) -> Void
    private var processingFailureCodesLogged = 0
    private var processingFailuresReported = 0
    private let onRecordingStarted: (@MainActor () -> Void)?
    private let activityReporter: @MainActor (MeetingActivityReport) -> Void
    @Published private var recordingMute = MeetingRecordingMuteFacts()
    private let calendarProvider: any MeetingRecordingCalendarProviding
    private let isCalendarEnabled: @MainActor () -> Bool
    private let readCallLink: @MainActor (MeetingApplicationIdentity) async -> MeetingCallLink?
    private let detectedCallApplication: @MainActor () -> MeetingApplicationIdentity?
    /// Seconds after recording starts to look again when no meeting was found: an invite made
    /// just before the call may not have synced to this Mac yet.
    private let calendarRetryDelays: [TimeInterval]
    private let titleGenerator: MeetingTitleGenerator
    private let titleTimeout: Duration
    private let hooks: [any MeetingLifecycleHook]
    /// One naming run per meeting. A newer transcript replaces the run for the older one.
    private var titleTasks: [MeetingSessionID: (id: UUID, task: Task<MeetingTitleGeneration.Outcome?, Never>)] = [:]
    private var savedMeetingNaming: Task<Void, Never>?
    static let correctionUndoStackCap = 50

    init(
        store: any MeetingSessionStoring,
        capture: any MeetingCaptureControlling,
        processing: any MeetingProcessingControlling,
        audioArbiter: any MeetingAudioActivityArbitrating,
        preferredMicrophoneUID: @escaping @MainActor () -> String? = { nil },
        speechActivityModel: MeetingCaptureSpeechActivityWorker.Factory? = nil,
        prepareSpeechActivity: @escaping @MainActor () async throws -> Void = {},
        settings: SettingsStore = .shared,
        locationResolver: (any MeetingLocationResolving)? = nil,
        defaultConfigurationResolver: (@MainActor (MeetingCaptureMode, String) async throws -> MeetingCaptureConfiguration)? = nil,
        // macOS source discovery for `defaultConfiguration`; nil keeps ScreenCaptureKit and Core
        // Audio. iOS starts through `defaultConfigurationResolver` and ignores both.
        availableApplications: (@Sendable () async throws -> [MeetingApplicationIdentity])? = nil,
        defaultMicrophone: (@Sendable (String?) async throws -> MeetingMicrophoneIdentity)? = nil,
        redactorProvider: @escaping @MainActor () throws -> (any TranscriptTextRedacting)? = { nil },
        validateRecordingModels: @escaping @MainActor () async throws -> Void = {},
        prepareRecordingDependencies: @escaping @MainActor (Set<MeetingDiarizationDependency>) async throws -> Void = { _ in },
        prepareRegisteredSpeakerResources: @escaping @MainActor (MeetingFinalProcessingConfiguration) async throws -> Void = {
            try await PichiMeetingProviderFactory.prepareSpeakerResources(for: $0)
        },
        validateFrozenRecordingConfiguration: @escaping @MainActor (MeetingFinalProcessingConfiguration) throws -> Void = { _ in },
        registeredModelsExistOnDisk: @escaping @MainActor (String) -> Bool? = { PichiMeetingProviderFactory.registeredModelsExistOnDisk(for: $0) },
        processingLogger: @escaping @MainActor (String) -> Void = { DebugLogger.shared.info($0, source: "MeetingSessionCoordinator") },
        failureReporter: @escaping @MainActor (MeetingFailureOperation, Error) -> Void = { _, _ in },
        onRecordingStarted: (@MainActor () -> Void)? = nil,
        activityReporter: @escaping @MainActor (MeetingActivityReport) -> Void = { _ in },
        // Pichi: the mobile app shares this file, and only the Mac reads Apple Calendar and browser tabs.
        calendarProvider: any MeetingRecordingCalendarProviding = {
            #if os(macOS)
            return EventKitMeetingCalendarProvider()
            #else
            return MeetingUnavailableCalendarProvider()
            #endif
        }(),
        isCalendarEnabled: @escaping @MainActor () -> Bool = { SettingsStore.shared.meetingCalendarEnabled },
        readCallLink: @escaping @MainActor (MeetingApplicationIdentity) async -> MeetingCallLink? = { application in
            #if os(macOS)
            return await MeetingCallLinkReader.read(application)
            #else
            return nil
            #endif
        },
        detectedCallApplication: @escaping @MainActor () -> MeetingApplicationIdentity? = { nil },
        calendarRetryDelays: [TimeInterval] = [20, 60, 180],
        titleGenerator: @escaping MeetingTitleGenerator = AppleIntelligenceMeetingTitler.generate,
        titleTimeout: Duration = MeetingTitleGeneration.timeout,
        watchNetwork: @escaping MeetingNetworkWatch = MeetingLocationAddressBackfill.systemNetwork,
        keepsNewAudioCompact: Bool = {
            #if os(iOS)
            return true
            #else
            return false
            #endif
        }(),
        compactsEarlierAudio: Bool = false,
        hasPowerForCompaction: @escaping @MainActor () -> Bool = { true },
        hooks: [any MeetingLifecycleHook] = []
    ) {
        self.store = store
        self.persistence = MeetingSessionPersistenceQueue(
            store: store, failureLogger: processingLogger, failureReporter: failureReporter
        )
        self.capture = capture
        self.processing = processing
        self.audioArbiter = audioArbiter
        self.speechActivityModel = speechActivityModel
        self.prepareSpeechActivity = prepareSpeechActivity
        self.preferredMicrophoneUID = preferredMicrophoneUID
        self.settings = settings
        self.locationResolver = locationResolver
        self.defaultConfigurationResolver = defaultConfigurationResolver
        #if os(macOS)
        self.availableApplications = availableApplications ?? { try await MeetingCaptureSourceCatalog.availableApplications() }
        self.defaultMicrophone = defaultMicrophone ?? { try await MeetingCaptureSourceCatalog.defaultMicrophone(preferredCoreAudioUID: $0) }
        #endif
        self.redactorProvider = redactorProvider
        self.validateRecordingModels = validateRecordingModels
        self.prepareRecordingDependencies = prepareRecordingDependencies
        self.prepareRegisteredSpeakerResources = prepareRegisteredSpeakerResources
        self.validateFrozenRecordingConfiguration = validateFrozenRecordingConfiguration
        self.registeredModelsExistOnDisk = registeredModelsExistOnDisk
        self.processingLogger = processingLogger
        self.failureReporter = failureReporter
        self.onRecordingStarted = onRecordingStarted
        self.activityReporter = activityReporter
        self.calendarProvider = calendarProvider
        self.isCalendarEnabled = isCalendarEnabled
        self.readCallLink = readCallLink
        self.detectedCallApplication = detectedCallApplication
        self.calendarRetryDelays = calendarRetryDelays
        self.titleGenerator = titleGenerator
        self.titleTimeout = titleTimeout
        self.hooks = hooks
        self.locationPreferenceObserver = settings.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.settings.meetingLocationEnabled else { return }
                self.locationTask?.cancel()
                self.addressBackfill?.forget()
            }
        }
        if let lookup = locationResolver as? any MeetingAddressLooking {
            self.addressBackfill = MeetingLocationAddressBackfill(
                lookup: lookup, watchNetwork: watchNetwork,
                isAllowed: { [weak self] in self?.mayLookUpAddresses ?? false },
                save: { [weak self] address, language, id, ownership in
                    await self?.addFoundAddress(address, language: language, to: id, expectedOwnership: ownership)
                })
        }
        if keepsNewAudioCompact {
            self.audioCompaction = MeetingAudioCompaction(
                store: store,
                isAllowed: { [weak self] in (self?.mayCompactAudio ?? false) && hasPowerForCompaction() },
                isFree: { [weak self] id in
                    guard let self, !self.isMutatingSession, !self.waitingProcessing.contains(id) else { return false }
                    return (try? self.assertSafeToMutate(sessionID: id)) != nil
                },
                saved: { [weak self] session in self?.refreshAudio(with: session) },
                // A Mac may stay on battery for hours, and nobody waits for this.
                retryDelay: compactsEarlierAudio ? .seconds(60) : .seconds(5),
                includesEarlier: compactsEarlierAudio)
        }
    }

    /// Validates lifecycle events alongside the capture handoff and deferred processing paths. Returns false, changing nothing, when the action is not
    /// possible now, such as a late capture event for a recording that is already stopping.
    @discardableResult
    private func send(_ action: MeetingAction) -> Bool {
        guard let next = self.state.next(on: action) else {
            DebugLogger.shared.log("Meeting action \(action) ignored in state \(self.state)", level: .warning, source: "MeetingSessionCoordinator")
            return false
        }
        switch action {
        case let .edit(id):
            // Changes to a meeting still in progress reach hooks when it finishes.
            guard !(self.state.isInProgress && self.state.sessionID == id) else { break }
            for hook in self.hooks {
                hook.meetingEdited(id)
            }
        default:
            self.state = next
        }
        return true
    }

    var currentSession: MeetingSession? {
        self.activeSession ?? self.latestCompletedSession
    }

    var isRecording: Bool {
        switch self.state {
        case .recording, .recordingDegraded:
            return true
        default:
            return false
        }
    }

    #if os(macOS)
    var isPaused: Bool {
        self.isPauseRequested && self.isRecording
    }

    /// The meeting keeps running, but audio from every track is left out until resumed.
    func setPaused(_ paused: Bool) {
        guard self.isRecording, !self.hasBlockingActivityTaskExceptStart, self.captureStopHandoff == nil,
              self.isPauseRequested != paused else { return }
        // A window chosen by hand was approved once and its video ends. The automatic call window
        // resumes with the audio and speaker observation. Continue tracking the call's mute while paused.
        MeetingWindowVideoIndicator.shared.setPaused(paused, session: self.activeSession?.id)
        self.capture.setPaused(paused)
        MeetingCallObservationService.shared.setSpeakerObservationPaused(paused, sessionID: self.activeSession?.id)
        self.isPauseRequested = paused
    }
    #endif

    var hasPendingStart: Bool {
        self.startReservation != nil
    }

    /// A recovery offer is not audio ownership. Only matching terminal states may
    /// be displaced; preparing/stopping and inconsistent states remain blocked.
    private var canBeginNewRecording: Bool {
        guard self.activityLease == nil else { return false }
        switch self.state {
        case .idle, .completed:
            return self.activeSession == nil
        case let .failed(id, _):
            return self.activeSession == nil ||
                (self.activeSession?.id == id && self.activeSession?.state == .failed)
        case let .interrupted(id):
            return self.activeSession == nil ||
                (self.activeSession?.id == id && self.activeSession?.state == .interrupted)
        case .preparing, .recording, .recordingDegraded, .stopping, .processing:
            return false
        }
    }

    var isProcessing: Bool {
        if case .processing = self.state { return true }
        return false
    }

    private var hasBlockingActivityTask: Bool {
        self.hasBlockingActivityTaskExceptStart || self.startReservation != nil
    }

    /// True when no capture/stop/interruption/termination/retry activity is in flight and the
    /// session isn't mid-transition — safe for the UI to offer delete/retry/record-again actions.
    var isQuiescent: Bool {
        !self.ownsRecordingWork && !self.isDeleting && !self.isMutatingSession
    }

    /// Pichi: a recording being made, stopped or transcribed. A quit finishes it in full, however long that takes.
    var ownsRecordingWork: Bool {
        guard !self.hasBlockingActivityTask, !self.isRecording, !self.isProcessing else { return true }
        switch self.state {
        case .preparing, .stopping:
            return true
        default:
            return false
        }
    }

    var elapsedTime: TimeInterval {
        guard let session = self.activeSession else { return 0 }
        if session.timebase.recordingTimePolicy == .hostMonotonicV1 {
            let end: UInt64
            if self.state == .stopping(session.id), let request = self.stopRequestedAt, request.sessionID == session.id {
                end = session.timebase.endedHostTime ?? request.hostTime
            } else { end = session.timebase.endedHostTime ?? mach_absolute_time() }
            let start = session.timebase.startedHostTime
            guard end >= start else { return 0 }
            return Double(end - start) * Double(session.timebase.machTimebaseNumerator)
                / Double(session.timebase.machTimebaseDenominator) / 1_000_000_000
        }
        // Freeze the visible timer immediately on Stop. The final persisted boundary is
        // supplied by capture after the audio runtime joins, not this UI request estimate.
        if self.state == .stopping(session.id), let request = self.stopRequestedAt, request.sessionID == session.id {
            return max(0, (session.endedAt ?? request.date).timeIntervalSince(session.startedAt))
        }
        return max(0, (session.endedAt ?? Date()).timeIntervalSince(session.startedAt))
    }

    var sourceDisplayName: String {
        self.currentSession?.captureSourceName ?? "Computer audio"
    }

    var microphoneDisplayName: String {
        self.currentSession?.selectedMicrophone.displayName ?? "Microphone"
    }

    func defaultConfiguration(
        mode: MeetingCaptureMode,
        title: String
    ) async throws -> MeetingCaptureConfiguration {
        try await self.defaultConfiguration(mode: mode, title: title, preferredBundleIdentifier: nil, preferredWindowID: nil)
    }

    /// Used by the auto-detection Start path: `preferredBundleIdentifier` is the detected app.
    /// For selected-application scope, `requirePreferredApplication` requires that exact app,
    /// even when a different fixed source is saved for manual starts.
    /// For system scope, detection is a start/title hint and cannot narrow the captured audio.
    /// `preferredWindowID` is threaded onto narrow identities when it still matches.
    /// SCK content and microphone identities are refreshed here rather than reused.
    func defaultConfiguration(
        mode: MeetingCaptureMode,
        title: String,
        preferredBundleIdentifier: String?,
        preferredWindowID: UInt32?,
        preferredProcessID: Int32? = nil,
        requirePreferredApplication: Bool = false
    ) async throws -> MeetingCaptureConfiguration {
        do {
            return try await self.performDefaultConfiguration(
                mode: mode, title: title,
                preferredBundleIdentifier: preferredBundleIdentifier, preferredWindowID: preferredWindowID,
                preferredProcessID: preferredProcessID, requirePreferredApplication: requirePreferredApplication)
        } catch {
            self.logFailure(.startConfiguration, error, " source=default mode=\(mode.rawValue) requirePreferred=\(requirePreferredApplication)")
            throw error
        }
    }

    private func performDefaultConfiguration(
        mode: MeetingCaptureMode,
        title: String,
        preferredBundleIdentifier: String?,
        preferredWindowID: UInt32?,
        preferredProcessID: Int32?,
        requirePreferredApplication: Bool
    ) async throws -> MeetingCaptureConfiguration {
        if let defaultConfigurationResolver { return try await defaultConfigurationResolver(mode, title) }
        #if os(macOS)
        // Freeze source intent and language before microphone/source discovery suspends.
        let defaults = self.settings.meetingRecordingDefaults
        let scope = defaults.effectiveApplicationAudioScope
        let languageCode = defaults.languageCode
            ?? PichiMeetingProviderFactory.defaultLanguageCode(for: self.settings.selectedSpeechModel.rawValue) ?? "ru"
        let storageMode: MeetingAudioStorageMode = self.settings.meetingSaveAudio ? .retainedFiles : .memoryOnly
        let speakerLabelsEnabled = self.settings.meetingSpeakerLabelsEnabled
        let speakerProcessingMode = self.settings.meetingSpeakerProcessingMode(for: mode)
        let piiRedactionEnabled = self.settings.meetingPIIRedactionEnabled
        let microphone = try await self.defaultMicrophone(self.preferredMicrophoneUID())
        var application: MeetingApplicationIdentity?
        if mode == .onlineCall, scope == .selectedApplication {
            let applications = try await self.availableApplications()
            application = try MeetingCaptureSourceCatalog.defaultApplication(
                defaults: defaults,
                applications: applications,
                preferredBundleIdentifier: preferredBundleIdentifier,
                preferredWindowID: preferredWindowID,
                preferredProcessID: preferredProcessID,
                requirePreferredApplication: requirePreferredApplication
            )
        } else {
            application = nil
        }
        return MeetingCaptureConfiguration(
            mode: mode,
            title: title,
            languageCode: languageCode,
            application: application,
            applicationAudioScope: mode == .onlineCall ? scope : nil,
            microphone: microphone,
            timestampDefaultTitle: true,
            audioStorageMode: storageMode,
            speakerLabelsEnabled: speakerLabelsEnabled,
            speakerProcessingMode: speakerProcessingMode,
            piiRedactionEnabled: piiRedactionEnabled
        )
        #else
        throw MeetingProcessingError.modelUnavailable
        #endif
    }

    private nonisolated static func usesPCMProcessing(_ configuration: MeetingCaptureConfiguration) -> Bool {
        configuration.audioStorageMode == .memoryOnly || configuration.effectiveSpeakerProcessingMode == .streaming
    }

    /// Optional recognition may be deferred while retained audio keeps recording. A request that
    /// explicitly names a backend the app cannot honor (unknown backend, language, input or mode)
    /// is a refusal contract, not an inference failure: nothing may start.
    private nonisolated static func isExplicitUnsupportedRequest(_ error: Error, _ configuration: MeetingCaptureConfiguration) -> Bool {
        guard configuration.transcriptionBackendID != nil else { return false }
        if let error = error as? MeetingBackendError {
            switch error {
            case .unknownBackend, .unsupportedInput, .unsupportedSpeakerProcessingMode,
                 .unsupportedLanguage, .unsupportedTrackTopology:
                return true
            default:
                return false
            }
        }
        return error is MeetingProviderOptionsError
    }

    /// The live caption tee receives the original voice. Its backlog must stay in RAM when
    /// masked audio is requested. Keep ordinary retained recordings on their existing route.
    nonisolated static func legacyCaptionStorage(
        for configuration: MeetingCaptureConfiguration, speechDeferred: Bool
    ) -> MeetingLiveAudioFIFO.Storage? {
        guard !self.usesPCMProcessing(configuration) else { return nil }
        guard configuration.maskSavedVoices == true else { return .anonymousFile }
        return speechDeferred ? nil : .memoryOnly
    }

    private nonisolated static func usesPCMProcessing(_ session: MeetingSession) -> Bool {
        session.audioStorageMode == .memoryOnly || session.effectiveSpeakerProcessingMode == .streaming
    }

    private func prepareRecordingSpeakerResources(
        for descriptor: MeetingBackendDescriptor, configuration: MeetingFinalProcessingConfiguration
    ) async throws {
        if configuration.effectiveSpeakerProcessingMode == .streaming,
           PichiMeetingProviderFactory.registeredBackendDescriptor(for: configuration.asrModel)?.id == descriptor.id {
            try await self.prepareRegisteredSpeakerResources(configuration)
        } else {
            try await self.prepareRecordingDependencies(descriptor.diarizationDependencies)
        }
    }

    @discardableResult
    func startRecording(configuration: MeetingCaptureConfiguration) async throws -> MeetingSession {
        return try await self.startRecording(configuration: configuration, passiveOffer: nil, resolvingSourceID: nil)
    }

    private func startRecording(
        configuration: MeetingCaptureConfiguration,
        passiveOffer: MeetingSession?,
        resolvingSourceID: MeetingSessionID?
    ) async throws -> MeetingSession {
        self.requestedStarts += 1
        defer { self.requestedStarts -= 1 }
        #if os(iOS)
        self.startTiming = (.now, [])
        #endif
        do {
            guard self.settings.fluidMeetEnabled else { throw MeetingCoordinatorError.featureDisabled }
            await self.yieldProcessingToRecording()
            self.markStart("yield")
            guard self.startReservation == nil else { throw MeetingCoordinatorError.recordingAlreadyActive }
            guard !self.hasBlockingActivityTask,
                  self.canBeginNewRecording, !self.isDeleting
            else { throw MeetingCoordinatorError.recordingAlreadyActive }
            let reservation = UUID()
            self.startReservation = reservation
            if DebugLogger.diagnosticsEnabled {
                DebugLogger.shared.info("captureID=\(reservation) phase=start_admitted uptimeMs=\(Int64(ProcessInfo.processInfo.systemUptime * 1000))", source: "MeetingCaptureStartup")
            }
            defer { if self.startReservation == reservation { self.startReservation = nil } }
            #if os(macOS)
            var configuration = configuration
            self.settings.applyCallObservation(to: &configuration)
            #endif
            await self.ensureRestored()
            self.markStart("restored")
            let passiveOffer = passiveOffer ?? self.activeSession.flatMap { offer in
                (offer.state == .interrupted || offer.state == .failed) ? offer : nil
            }
            return try await self.performStartRecording(
                configuration: configuration,
                passiveOffer: passiveOffer,
                resolvingSourceID: resolvingSourceID,
                reservation: reservation
            )
        } catch {
            self.logFailure(.start, error, " mode=\(configuration.mode.rawValue) recordAgain=\(resolvingSourceID != nil)")
            self.continueWaitingProcessing()
            if self.sweepSkippedForStart {
                Task { @MainActor [weak self] in await self?.runSkippedSweep() }
            }
            throw error
        }
    }

    private func markStart(_ step: String) {
        guard let timing = self.startTiming else { return }
        let elapsed = timing.began.duration(to: .now).components
        let milliseconds = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        self.startTiming?.steps.append("\(step)Ms=\(milliseconds)")
    }

    private func performStartRecording(
        configuration: MeetingCaptureConfiguration,
        passiveOffer: MeetingSession?,
        resolvingSourceID: MeetingSessionID?,
        reservation: UUID
    ) async throws -> MeetingSession {
        try Task.checkCancellation()
        guard self.settings.fluidMeetEnabled else { throw MeetingCoordinatorError.featureDisabled }
        // The existing storage/admission owner resolves security policy for every
        // recording entry point before backend checks or microphone permission work.
        var configuration = configuration
        var speechDeferredAtStart = false
        func deferSpeechAtStart(_ stage: String, _ error: Error? = nil) {
            speechDeferredAtStart = true
            self.processingLogger("Meeting start speech_deferred stage=\(stage)" + (error.map { " errorCode=\(MeetingSessionFailure.diagnosticCode(for: $0))" } ?? ""))
        }
        let persistencePolicy = try await self.store.prepareCapturePersistencePolicy()
        self.markStart("policy")
        if persistencePolicy.requiresPIIRedaction {
            guard configuration.piiRedactionEnabled == true else {
                throw NSError(domain: "ProtectedRecording", code: 1, userInfo: [NSLocalizedDescriptionKey:
                    AppLocalization.text("cloud.automatic.requiresPrivacy", defaultValue: "Turn on Data cleanup before recording with automatic protected delivery.")])
            }
        }
        if persistencePolicy.requiresEncryptedPersistence {
            configuration.audioStorageMode = .memoryOnly
            configuration.requiresEncryptedPersistence = true
        }
        try Task.checkCancellation()
        try configuration.validate()
        let selectedModelID = self.settings.selectedSpeechModel.rawValue
        let savedBackendID = self.settings.meetingTranscriptionBackendID
        // A dictation-only choice still records with a registered model, so live text, speaker
        // labels and the final transcript come from one model that knows the meeting's language.
        let meetingModelID = configuration.transcriptionBackendID != nil ? selectedModelID
            : PichiMeetingProviderFactory.meetingModelID(for: selectedModelID, savedBackendID: savedBackendID,
                isInstalled: self.registeredModelsExistOnDisk)
        let selectedSpeechModel = SettingsStore.SpeechModel(rawValue: meetingModelID) ?? self.settings.selectedSpeechModel
        if configuration.transcriptionBackendID == nil,
           PichiMeetingProviderFactory.registeredLanguageCodes(for: meetingModelID) != nil {
            // Every entry point may carry a language saved for another model.
            configuration.languageCode = PichiMeetingProviderFactory.meetingLanguageCode(
                saved: configuration.languageCode, modelID: meetingModelID)
        }
        configuration = PichiMeetingProviderFactory.applyingTranscriptOnlyStreamingSupport(
            to: configuration, selectedModelID: meetingModelID, isAppleSilicon: CPUArchitecture.isAppleSilicon)
        let requestedBackendID = configuration.transcriptionBackendID.map(MeetingBackendID.init(rawValue:))
            ?? PichiMeetingProviderFactory.selectedBackendID(languageCode: configuration.languageCode,
                selectedModelID: meetingModelID, savedBackendID: savedBackendID)
        if configuration.transcriptionBackendID == nil,
           PichiMeetingProviderFactory.registeredLanguageCodes(for: meetingModelID) != nil {
            do {
                _ = try MeetingProviderOptions.resolve(MeetingFinalProcessingConfiguration(asrModel: meetingModelID,
                    languageCode: configuration.languageCode, speakerLabelsEnabled: configuration.speakerLabelsEnabled ?? true,
                    speakerProcessingMode: configuration.effectiveSpeakerProcessingMode))
            } catch {
                if configuration.audioStorageMode == .memoryOnly || Task.isCancelled { throw error }
                deferSpeechAtStart("provider_options", error)
            }
        }
        guard self.startReservation == reservation,
              self.activeSession?.id == passiveOffer?.id,
              !self.hasBlockingActivityTaskExceptStart,
              self.canBeginNewRecording, !self.isDeleting
        else {
            throw MeetingCoordinatorError.recordingAlreadyActive
        }
        guard !self.isMutatingSession else {
            throw MeetingCoordinatorError.maintenanceInProgress
        }

        // Reject unsupported strict input through the real backend factory before download
        // owners or microphone permission prompts run. Repeat after prompts in case selection
        // changed while they were open; final preparation still binds the exact session request.
        let initialDescriptor: MeetingBackendDescriptor?
        do { initialDescriptor = try self.processing.validateRecordingInput(configuration: configuration, backendID: requestedBackendID) }
        catch {
            if configuration.audioStorageMode == .memoryOnly || Task.isCancelled
                || Self.isExplicitUnsupportedRequest(error, configuration) { throw error }
            initialDescriptor = nil; deferSpeechAtStart("input_validation", error)
        }
        var validationSnapshot = PichiMeetingProviderFactory.validationConfiguration(
            backendID: requestedBackendID, languageCode: configuration.languageCode,
            preferredASRModel: selectedSpeechModel,
            diarizationEnabled: configuration.speakerLabelsEnabled ?? true,
            speakerProcessingMode: configuration.effectiveSpeakerProcessingMode)
        validationSnapshot.recordingTimePolicy = self.capture.recordingTimePolicy
        do { try initialDescriptor?.validateSpeakerProcessingMode(configuration: validationSnapshot, mode: configuration.mode) }
        catch {
            if configuration.audioStorageMode == .memoryOnly || Task.isCancelled
                || Self.isExplicitUnsupportedRequest(error, configuration) { throw error }
            deferSpeechAtStart("speaker_mode_validation", error)
        }
        // Explicit registered requests require a preinstalled artifact. Capture its identity
        // before any dependency work or permission prompt and retain this exact snapshot.
        let explicitRecordingConfiguration: MeetingFinalProcessingConfiguration?
        if configuration.transcriptionBackendID != nil {
          do {
            var snapshot = try await PichiMeetingProviderFactory.frozenConfiguration(backendID: requestedBackendID,
                languageCode: configuration.languageCode, preferredASRModel: selectedSpeechModel,
                diarizationEnabled: configuration.speakerLabelsEnabled ?? true,
                speakerProcessingMode: configuration.effectiveSpeakerProcessingMode)
            snapshot.recordingTimePolicy = self.capture.recordingTimePolicy
            let registeredOverride = PichiMeetingProviderFactory.registeredBackendDescriptor(for: snapshot.asrModel)?.id == requestedBackendID
            try PichiMeetingProviderFactory.validateRecordingConfiguration(snapshot,
                isAppleSilicon: CPUArchitecture.isAppleSilicon, requiresInstalledArtifact: registeredOverride,
                captureMode: configuration.mode)
            try self.validateFrozenRecordingConfiguration(snapshot)
            explicitRecordingConfiguration = snapshot
          } catch {
            if configuration.audioStorageMode == .memoryOnly || Task.isCancelled
                || Self.isExplicitUnsupportedRequest(error, configuration) { throw error }
            explicitRecordingConfiguration = nil; deferSpeechAtStart("explicit_configuration", error)
          }
        } else { explicitRecordingConfiguration = nil }
        // Permission prompts are outside the exclusive audio lease. A prompt can remain
        // open indefinitely; reserving meeting audio first would unnecessarily block dictation.
        // This callback belongs to the ambient selected-ASR lifecycle. Explicit requests
        // are prepared by the existing requested-backend pipeline/runtime owners below.
        // Installed registered providers already have an owned preparation scope: the PCM
        // attempt or the optional live-caption worker, followed by frozen final processing.
        // Warming the ambient provider here would load it twice and delay microphone start.
        // Retained capture writes independently while optional live captions are preparing.
        // A missing installation still uses the existing download owner before admission.
        if configuration.transcriptionBackendID == nil,
           self.registeredModelsExistOnDisk(meetingModelID) != true {
            if configuration.audioStorageMode != .memoryOnly, Self.usesPCMProcessing(configuration) {
                deferSpeechAtStart("model_not_installed")
            } else {
                do { try await self.validateRecordingModels() }
                catch {
                    if configuration.audioStorageMode == .memoryOnly || Task.isCancelled { throw error }
                    deferSpeechAtStart("model_validation", error)
                }
            }
        }
        try Task.checkCancellation()
        guard self.settings.fluidMeetEnabled else { throw MeetingCoordinatorError.featureDisabled }
        guard self.settings.selectedSpeechModel.rawValue == selectedModelID,
              self.settings.meetingTranscriptionBackendID == savedBackendID else { throw CancellationError() }
        if self.speechActivityModel != nil {
            // The synchronous model factory only opens an existing local artifact. Its
            // optional resource operation must also run for installed/explicit ASR routes,
            // before permission prompts or the exclusive recording lease are acquired.
            do {
                try await self.prepareSpeechActivity()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                DebugLogger.shared.warning(
                    "Optional speech activity preparation failed; capture and recognition remain available.",
                    source: "MeetingSessionCoordinator")
            }
            try Task.checkCancellation()
            guard self.settings.fluidMeetEnabled else { throw MeetingCoordinatorError.featureDisabled }
            guard self.startReservation == reservation, self.terminationTask == nil,
                  self.settings.selectedSpeechModel.rawValue == selectedModelID,
                  self.settings.meetingTranscriptionBackendID == savedBackendID else { throw CancellationError() }
        }
        let dependencyDescriptor = initialDescriptor
            ?? PichiMeetingProviderFactory.registeredBackendDescriptor(for: meetingModelID)
        if configuration.audioStorageMode == .memoryOnly, configuration.speakerLabelsEnabled != false, let dependencyDescriptor,
           CPUArchitecture.isAppleSilicon || !dependencyDescriptor.allowsTranscriptOnlyOnUnsupportedHardware || Self.usesPCMProcessing(configuration) {
            do { try await self.prepareRecordingSpeakerResources(for: dependencyDescriptor, configuration: validationSnapshot) }
            catch {
                if configuration.audioStorageMode == .memoryOnly || Task.isCancelled { throw error }
                deferSpeechAtStart("speaker_resources", error)
            }
        }
        try Task.checkCancellation()
        guard self.settings.fluidMeetEnabled else { throw MeetingCoordinatorError.featureDisabled }
        guard self.settings.selectedSpeechModel.rawValue == selectedModelID,
              self.settings.meetingTranscriptionBackendID == savedBackendID else { throw CancellationError() }
        try await self.capture.preflightPermissions()
        self.markStart("permission")
        try Task.checkCancellation()
        guard self.settings.fluidMeetEnabled else { throw MeetingCoordinatorError.featureDisabled }
        guard self.settings.selectedSpeechModel.rawValue == selectedModelID,
              self.settings.meetingTranscriptionBackendID == savedBackendID else { throw CancellationError() }
        guard self.startReservation == reservation,
              self.activeSession?.id == passiveOffer?.id,
              !self.hasBlockingActivityTaskExceptStart,
              self.canBeginNewRecording, !self.isDeleting
        else {
            throw MeetingCoordinatorError.recordingAlreadyActive
        }
        guard !self.isMutatingSession else {
            throw MeetingCoordinatorError.maintenanceInProgress
        }

        let publicationConfiguration = configuration
        let recordingRedactor: (any TranscriptTextRedacting)?
        do { recordingRedactor = configuration.piiRedactionEnabled == true ? try self.redactorProvider() : nil }
        catch {
            if configuration.audioStorageMode == .memoryOnly || Task.isCancelled { throw error }
            recordingRedactor = nil; deferSpeechAtStart("redactor", error)
        }
        if configuration.piiRedactionEnabled == true {
            // Explicit meeting/input metadata is user-authored. Only recognized speech is
            // redacted; warming NER here would also delay microphone admission.
            if recordingRedactor == nil {
                if configuration.audioStorageMode == .memoryOnly { throw MeetingPrivacyPublicationError.redactorUnavailable }
                deferSpeechAtStart("redactor_unavailable")
            }
        }
        let lease = try await self.audioArbiter.acquireMeetingCapture()
        self.markStart("lease")
        let recordingSessionID = UUID()
        let recordingModelID: String
        let recordingBackendID: MeetingBackendID
        var recordingASRConfiguration: MeetingFinalProcessingConfiguration
        let recordingLiveModelID: String
        var recordingLiveConfiguration: MeetingFinalProcessingConfiguration
        let recordingProfileOwnership: MeetingProfileOwnership?
        do {
            try Task.checkCancellation()
            guard self.settings.fluidMeetEnabled else { throw MeetingCoordinatorError.featureDisabled }
            guard self.startReservation == reservation,
                  self.activeSession?.id == passiveOffer?.id,
                  !self.hasBlockingActivityTaskExceptStart,
                  self.canBeginNewRecording, !self.isDeleting, !self.isMutatingSession
            else {
                throw CancellationError()
            }
            // Model installation and permission prompts run before the capture lease. Keep
            // their chosen model pinned; only freeze its installed artifact after preparation.
            guard self.settings.selectedSpeechModel.rawValue == selectedModelID,
              self.settings.meetingTranscriptionBackendID == savedBackendID else { throw CancellationError() }
            // The microphone gets ready while the meeting is admitted and written.
            await self.capture.prepareInput(sessionID: recordingSessionID, configuration: configuration)
            recordingModelID = meetingModelID
            recordingBackendID = requestedBackendID
            let admittedPCMDescriptor: MeetingBackendDescriptor?
            do { admittedPCMDescriptor = try self.processing.validateRecordingInput(configuration: configuration, backendID: recordingBackendID) }
            catch {
                if configuration.audioStorageMode == .memoryOnly || Task.isCancelled
                    || Self.isExplicitUnsupportedRequest(error, configuration) { throw error }
                admittedPCMDescriptor = nil; deferSpeechAtStart("recording_input_validation", error)
            }
            if configuration.audioStorageMode == .memoryOnly, !speechDeferredAtStart, configuration.speakerLabelsEnabled != false,
               let descriptor = admittedPCMDescriptor ?? PichiMeetingProviderFactory.registeredBackendDescriptor(for: recordingModelID),
               CPUArchitecture.isAppleSilicon || !descriptor.allowsTranscriptOnlyOnUnsupportedHardware || Self.usesPCMProcessing(configuration) {
                do { try await self.prepareRecordingSpeakerResources(for: descriptor, configuration: validationSnapshot) }
                catch {
                    if configuration.audioStorageMode == .memoryOnly || Task.isCancelled { throw error }
                    deferSpeechAtStart("recording_speaker_resources", error)
                }
                try Task.checkCancellation()
            guard self.settings.fluidMeetEnabled else { throw MeetingCoordinatorError.featureDisabled }
                guard self.startReservation == reservation,
                      self.settings.selectedSpeechModel.rawValue == selectedModelID,
                      self.settings.meetingTranscriptionBackendID == savedBackendID,
                      self.terminationTask == nil, !self.isMutatingSession else { throw CancellationError() }
            }
            if speechDeferredAtStart {
                recordingASRConfiguration = validationSnapshot
            } else if let explicitRecordingConfiguration {
                recordingASRConfiguration = explicitRecordingConfiguration
            } else {
              do {
                recordingASRConfiguration = try await PichiMeetingProviderFactory.frozenConfiguration(
                    backendID: recordingBackendID,
                    languageCode: configuration.languageCode,
                    preferredASRModel: selectedSpeechModel,
                    diarizationEnabled: configuration.speakerLabelsEnabled ?? true,
                    speakerProcessingMode: configuration.effectiveSpeakerProcessingMode
                )
              } catch {
                if configuration.audioStorageMode == .memoryOnly || Task.isCancelled { throw error }
                recordingASRConfiguration = validationSnapshot; deferSpeechAtStart("frozen_configuration", error)
              }
                guard self.startReservation == reservation,
                      self.settings.selectedSpeechModel.rawValue == selectedModelID,
                      self.settings.meetingTranscriptionBackendID == savedBackendID,
                      self.terminationTask == nil, !self.isMutatingSession else { throw CancellationError() }
            }
            if !speechDeferredAtStart {
                _ = try MeetingProviderOptions.resolve(recordingASRConfiguration)
                try self.validateFrozenRecordingConfiguration(recordingASRConfiguration)
            }
            recordingLiveModelID = PichiMeetingProviderFactory.liveModelID(backendID: recordingBackendID,
                configuration: recordingASRConfiguration, selectedModelID: recordingModelID)
            if Self.legacyCaptionStorage(for: configuration, speechDeferred: speechDeferredAtStart) != nil,
               recordingLiveModelID != recordingASRConfiguration.asrModel,
               case .buffered = MeetingLiveTranscriptionCoordinator.captionRoute(
                   languageCode: configuration.languageCode, modelID: recordingLiveModelID) {
                // The compatibility executor may not bind its ASR model. Preserve its existing
                // selected-model caption route, but freeze that provider before capture too.
                recordingLiveConfiguration = try await PichiMeetingProviderFactory.frozenConfiguration(
                    asrModel: recordingLiveModelID, languageCode: configuration.languageCode)
            } else { recordingLiveConfiguration = recordingASRConfiguration }
            try Task.checkCancellation()
            guard self.startReservation == reservation,
                  self.settings.selectedSpeechModel.rawValue == selectedModelID,
                  self.settings.meetingTranscriptionBackendID == savedBackendID,
                  self.terminationTask == nil, !self.isMutatingSession else { throw CancellationError() }
            recordingProfileOwnership = try await self.store.captureOwnership(for: recordingSessionID, configuration: configuration)
            guard self.startReservation == reservation, self.terminationTask == nil,
                  !Task.isCancelled else { throw CancellationError() }
        } catch {
            await self.capture.discardPreparedInput(sessionID: recordingSessionID)
            await self.store.cancelCaptureAdmission(for: recordingSessionID)
            await self.audioArbiter.release(lease)
            throw error
        }
        self.activityLease = lease
        let generation = UUID()
        self.captureStopHandoff = nil
        self.captureGeneration = generation
        #if os(macOS)
        self.isPauseRequested = false
        #endif
        self.degradeReason = nil
        self.silenceWatchdogActive = false
        self.operationGeneration = generation
        if passiveOffer != nil {
            self.activeSession = nil
            self.trackHealth = [:]
            self.send(.reset)
        }
        let timebase = Self.makeTimebase(recordingTimePolicy: self.capture.recordingTimePolicy)
        recordingASRConfiguration.recordingTimePolicy = timebase.recordingTimePolicy
        recordingLiveConfiguration.recordingTimePolicy = timebase.recordingTimePolicy
        var session = MeetingSession(id: recordingSessionID, configuration: publicationConfiguration, timebase: timebase)
        session.profileOwnership = recordingProfileOwnership
        session.recordingBackendID = recordingBackendID.rawValue
        session.recordingASRModel = recordingASRConfiguration.asrModel
        session.recordingASRArtifactFingerprint = recordingASRConfiguration.asrArtifactFingerprint
        session.retention.retainAudioUntil = self.settings.meetingAudioRetentionPolicy
            .retainUntil(startedAt: session.startedAt)
        if self.audioCompaction != nil, configuration.audioStorageMode != .memoryOnly { session.retention.compactsAudio = true }
        #if os(macOS)
        session.communicationModuleID = session.capturedApplication.flatMap {
            MeetingCommunicationModuleHost.nativeModuleID(bundleIdentifier: $0.bundleIdentifier)
        }
        #endif
        self.activeSession = session
        self.markStart("admitted")
        self.state = .preparing(session.id)
        self.waitingProcessing.passedFailureID = nil
        #if os(macOS)
        self.microphoneMuteState = configuration.mode.capturesComputerAudio ? .unmuted : .notApplicable
        self.callMicrophoneConfirmed = false
        let followsCallMicrophone = configuration.mode.capturesComputerAudio && configuration.followCallMicrophone != false
        self.recordingMute = MeetingRecordingMuteFacts(
            followsCallMicrophone: followsCallMicrophone,
            observation: followsCallMicrophone ? .notBound : .off
        )
        #else
        self.recordingMute = MeetingRecordingMuteFacts()
        #endif
        self.startupTrackHealth.removeAll()
        self.startupWriterFailures.removeAll()
        defer { self.startupTrackHealth.removeAll() }
        var captureStarted = false
        var captureStartAttempted = false

        await self.joinPendingSpeechTeardown()
        let captureOrigin = MeetingLiveOriginBox()
        if timebase.recordingTimePolicy == .hostMonotonicV1 || (configuration.mode.capturesComputerAudio && Self.usesPCMProcessing(configuration)) {
            let seconds = Double(timebase.startedHostTime) * Double(timebase.machTimebaseNumerator)
                / Double(timebase.machTimebaseDenominator) / 1_000_000_000
            let origin = CMTime(seconds: seconds, preferredTimescale: 1_000_000_000)
            if timebase.recordingTimePolicy != nil { _ = captureOrigin.freeze(origin) }
            else { _ = captureOrigin.establish(origin) }
        }
        let liveTranscriptionCoordinator = MeetingLiveTranscriptionCoordinator(originBox: captureOrigin,
            onResolvedAudioWithoutCaption: { [weak self] source, start, end in
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                    MainActor.assumeIsolated {
                        guard let self, generation == self.captureGeneration,
                              let capture = self.pendingSpeechCapture else { return }
                        self.pendingSpeech = capture.acknowledgeResolvedAudio(source: source, start: start, end: end)
                    }
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }) { [weak self] snapshot in
            // Common-modes trampoline, not the main dispatch queue: the queue is starved while the
            // user drags a window (event-tracking mode), which froze live captions mid-drag.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated {
                    guard let self,
                          self.liveTranscriptionCoordinator != nil,
                          generation == self.captureGeneration,
                          snapshot.revision > self.lastLiveSourceRevision
                    else { return }
                    self.lastLiveSourceRevision = snapshot.revision
                    self.publishLiveTranscript(snapshot, generation: generation, redactor: recordingRedactor)
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        let pendingDiagnosticID = UUID()
        self.pendingSpeechDiagnosticID = pendingDiagnosticID
        let pendingDiagnostics: (@Sendable (MeetingPendingSpeechProjection.DiagnosticEvent) -> Void)?
        if DebugLogger.diagnosticsEnabled {
            pendingDiagnostics = { event in
                DebugLogger.shared.logLazy(level: .debug, source: "MeetingPendingSpeech") {
                    "captureID=\(pendingDiagnosticID.uuidString) \(event.logFields)"
                }
            }
        } else { pendingDiagnostics = nil }
        await MeetingTimelineTrace.shared?.claimSession(session.id.uuidString)
        let pendingSpeechCapture = MeetingPendingSpeechCapture(originBox: captureOrigin,
            activityModel: self.speechActivityModel,
            activitySources: configuration.mode.capturesComputerAudio ? [.you, .them] : [.you], diagnostics: pendingDiagnostics) { [weak self] snapshot in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.captureGeneration == generation,
                      self.pendingSpeechCapture != nil,
                      snapshot.revision > self.pendingSpeech.revision else {
                    self.logPendingSpeechState("capture_snapshot_rejected", incomingRevision: snapshot.revision,
                        incomingCaptureID: pendingDiagnosticID)
                    return
                }
                self.pendingSpeech = snapshot
                self.logPendingSpeechState("capture_snapshot_published", incomingRevision: snapshot.revision)
            }
        }
        MeetingTimelineTrace.shared?.record("capture_started", fields: ["sessionID": session.id.uuidString,
            "captureID": pendingDiagnosticID.uuidString, "vadConfigured": String(self.speechActivityModel != nil)])
        self.pendingSpeechCapture = pendingSpeechCapture
        self.pendingSpeech = MeetingPendingSpeechSnapshot(isCapturing: true)
        self.logPendingSpeechState("capture_started")
        self.liveTranscriptionCoordinator = liveTranscriptionCoordinator
        self.liveTranscript = .empty
        self.lastLiveSpeechAt = nil
        // Deferred speech must not start (and immediately tear down) a live recognizer: that would begin
        // the very model installation or inference whose failure deferred it. Without one, the capture
        // tee below offers it nothing.
        let captionStorage = speechDeferredAtStart
            ? nil : Self.legacyCaptionStorage(for: configuration, speechDeferred: speechDeferredAtStart)
        if let captionStorage {
            liveTranscriptionCoordinator.start(
                mode: configuration.mode,
                languageCode: configuration.languageCode,
                modelID: recordingLiveModelID,
                artifactFingerprint: recordingLiveConfiguration.asrArtifactFingerprint,
                configuration: recordingLiveConfiguration,
                storage: captionStorage
            )
        }

        do {
            self.markStart("teardown")
            try await self.store.create(session)
            self.markStart("created")
            let sessionDirectory = try await self.store.sessionDirectory(for: session.id)
            guard self.startReservation == reservation,
                  self.operationGeneration == generation,
                  self.terminationTask == nil,
                  !Task.isCancelled
            else { throw CancellationError() }
            if Self.usesPCMProcessing(configuration), !speechDeferredAtStart {
                do {
                    self.memoryCheckpointGeneration = generation
                    self.endedPCMSources.removeAll()
                    if session.audioStorageMode != .memoryOnly, configuration.effectiveSpeakerProcessingMode == .streaming {
                        let id = session.id
                        let delivery = MeetingProtectedPCMDelivery(consume: { [weak self] event in
                            guard let self else { throw CancellationError() }
                            try self.acceptRetainedPCM(event, sessionID: id, generation: generation)
                        }, failed: { [weak self] error in
                            guard !(error is CancellationError), let self else { return }
                            self.handleCaptureEvent(
                                .interrupted(
                                    kind: .liveTranscriptionDeferred,
                                    trackID: nil,
                                    detail: AppLocalization.text("Audio recording continues. Live transcription will be retried later.")
                                ),
                                generation: generation
                            )
                        })
                        self.retainedPCMDelivery = delivery
                        try await self.processing.prepareMemoryAudio(
                            session: session,
                            sessionDirectory: sessionDirectory,
                            privacyRedactor: recordingRedactor,
                            delivery: delivery,
                            trackConfidentlyNonSpeech: .init(capture: pendingSpeechCapture)
                        )
                    } else {
                        _ = try await self.processing.prepareMemoryAudio(
                            session: session, sessionDirectory: sessionDirectory, privacyRedactor: recordingRedactor, checkpoint: { [weak self] batch in
                                guard let self, self.memoryCheckpointGeneration == generation else { throw CancellationError() }
                                try await self.checkpointMemoryTranscript(batch, sessionID: session.id, generation: generation)
                            }, trackPreview: { [weak self] kind, partial in
                                guard let self, self.memoryCheckpointGeneration == generation,
                                      self.activeSession?.id == session.id else { throw CancellationError() }
                                let source: MeetingLiveSpeaker = kind == .microphone ? .you : .them
                                if partial?.endsRecording == true { self.endedPCMSources.insert(source) }
                                self.liveTranscript = self.liveTranscript.settingPartial(partial, for: source)
                                self.liveTranscript.endsRecording = self.hasEveryPCMSourceEnded
                                self.liveTranscript.revision += 1
                                self.liveTranscript.availability = .available
                                self.reconcilePendingSpeech()
                                // This is an accepted protected display value, not durable history or a
                                // rendered frame. Optional chaining also avoids metadata work when off.
                                MeetingTimelineTrace.shared?.record("protected_live_publication", fields: [
                                    "sessionID": session.id.uuidString, "generation": generation.uuidString,
                                    "stage": "pcm-protected-preview", "source": source == .you ? "you" : "them",
                                    "transcriptRevision": String(self.liveTranscript.revision),
                                    "partialPresent": String(self.liveTranscript.partials[source] != nil),
                                    "partialID": self.liveTranscript.partials[source]?.id.uuidString ?? "unavailable",
                                    "sourceStartSeconds": self.liveTranscript.partials[source].map { String($0.start) } ?? "unavailable",
                                    "sourceEndSeconds": self.liveTranscript.partials[source]?.end.map { String($0) } ?? "unavailable",
                                    "utf16Count": String(self.liveTranscript.partials[source]?.text.utf16.count ?? 0),
                                    "publicationScope": "accepted-coordinator-assignment-not-render-frame",
                                ])
                            }, trackConfidentlyNonSpeech: .init(capture: pendingSpeechCapture)
                        )
                    }
                } catch {
                    if configuration.audioStorageMode == .memoryOnly || Task.isCancelled { throw error }
                    await self.finishMemoryCheckpointDrain(sessionID: session.id)
                    self.memoryCheckpointGeneration = nil
                    deferSpeechAtStart("memory_audio", error)
                }
            }
            if speechDeferredAtStart {
                self.handleCaptureEvent(.interrupted(kind: .liveTranscriptionDeferred, trackID: nil,
                    detail: AppLocalization.text("Audio recording continues. Live transcription will be retried later.")), generation: generation)
                session = self.activeSession ?? session
            }
            guard self.startReservation == reservation, self.operationGeneration == generation,
                  self.terminationTask == nil, !Task.isCancelled else { throw CancellationError() }
            captureStartAttempted = true
            self.markStart("live")
            if DebugLogger.diagnosticsEnabled {
                DebugLogger.shared.info("captureID=\(reservation) phase=capture_requested uptimeMs=\(Int64(ProcessInfo.processInfo.systemUptime * 1000))", source: "MeetingCaptureStartup")
            }
            let startResult = try await self.capture.start(
                session: session,
                configuration: publicationConfiguration,
                sessionDirectory: sessionDirectory,
                eventHandler: { [weak self] event in
                    // Preserve failure/recovery emission order across the capture-to-main hop.
                    DispatchQueue.main.async { [weak self] in
                        self?.routeCaptureEvent(event, generation: generation)
                    }
                },
                liveAudioHandler: { [weak liveTranscriptionCoordinator, pendingSpeechCapture] kind, sampleBuffer in
                    pendingSpeechCapture.offer(kind: kind, sampleBuffer: sampleBuffer)
                    // The strict consumer already owns inference. Its tee supplies only scalar
                    // presentation activity, never another live recognizer or PCM queue.
                    if captionStorage != nil {
                        liveTranscriptionCoordinator?.offer(kind: kind, sampleBuffer: sampleBuffer)
                    }
                }
            )
            captureStarted = true
            if DebugLogger.diagnosticsEnabled {
                DebugLogger.shared.info("captureID=\(reservation) phase=capture_started uptimeMs=\(Int64(ProcessInfo.processInfo.systemUptime * 1000))", source: "MeetingCaptureStartup")
            }
            guard self.operationGeneration == generation, !Task.isCancelled else {
                throw CancellationError()
            }
            if let microphoneTrack = startResult.tracks.first(where: { $0.kind == .microphone }) {
                liveTranscriptionCoordinator.setMicrophoneCaptureMethod(microphoneTrack.captureMethod)
            }
            session.audioTracks = startResult.tracks
            for index in session.audioTracks.indices {
                if let health = self.startupTrackHealth[session.audioTracks[index].id] {
                    session.audioTracks[index].health = health
                }
            }
            self.startupTrackHealth.removeAll()
            // Capture can report its first writer failure before start() returns. Preserve that
            // one-shot event and the settled writer health instead of replacing them with the
            // original preparing snapshot.
            session.events = self.activeSession?.events ?? session.events
            if Self.usesPCMProcessing(configuration), let latest = self.activeSession {
                session.transcriptSegments = latest.transcriptSegments
                session.speakers = latest.speakers
                session.transcriptIsComplete = latest.transcriptIsComplete
            }
            if let firstPresentationTime = startResult.firstPresentationTime {
                session.timebase.firstPresentationTime = firstPresentationTime
            }
            let hasOtherDegradedTrack = session.audioTracks.contains {
                $0.health.status == .degraded && !self.startupWriterFailures.contains($0.id)
            }
            let startedDegraded = self.degradeReason != nil || hasOtherDegradedTrack || !self.startupWriterFailures.isEmpty
            session.state = startedDegraded ? .recordingDegraded : .recording
            if startedDegraded {
                self.degradeReason = hasOtherDegradedTrack ? .sticky : (self.degradeReason ?? .startupWriterFailure)
            }
            session.updatedAt = Date()
            self.carryLiveNotes(into: &session)
            self.activeSession = session
            self.trackHealth = Dictionary(uniqueKeysWithValues: session.audioTracks.map { ($0.kind, $0.health) })
            self.recordingsBegun += 1
            self.markStart("capture")
            self.state = startedDegraded ? .recordingDegraded(session.id) : .recording(session.id)
            Self.captureStarted?(session.id)
            if let timing = self.startTiming {
                self.processingLogger("Meeting start_timing session=\(session.id) \(timing.steps.joined(separator: " "))")
                self.startTiming = nil
            }
            // A streaming recording listens from its first sample, so a quiet start is not "captions have not
            // started". The older caption route reports its own loading and readiness.
            if Self.usesPCMProcessing(configuration), self.liveTranscript.availability == MeetingLiveTranscriptSnapshot.empty.availability {
                self.liveTranscript.availability = .available
                self.liveTranscript.revision += 1
            }
            do {
                if self.retainedPCMDelivery != nil { try await self.persistence.save(session) }
                else { try await self.store.save(session) }
            } catch {
                self.logFailure(.save, error, " context=start_initial session=\(session.id)")
                self.handleCaptureEvent(.interrupted(kind: .metadataPersistenceDelayed, trackID: nil,
                    detail: AppLocalization.text("Audio recording continues. Metadata recovery is pending.")), generation: generation)
                session = self.activeSession ?? session
            }
            guard self.startReservation == reservation,
                  self.operationGeneration == generation, !Task.isCancelled
            else {
                throw CancellationError()
            }
            // A meeting waiting for its transcription is not replaced by the new one: resolving it would
            // let retention delete the audio it is waiting with.
            if let resolvingSourceID, !self.waitingProcessing.contains(resolvingSourceID) {
                // Keep the start reservation held while serializing the explicit
                // Record Again resolution against queued corrections/deletes.
                await self.flushQueuedPersistence()
                guard self.startReservation == reservation,
                      self.operationGeneration == generation, !Task.isCancelled
                else {
                    throw CancellationError()
                }
                if var source = try? await self.store.load(id: resolvingSourceID) {
                    guard self.startReservation == reservation,
                          self.operationGeneration == generation, !Task.isCancelled
                    else {
                        throw CancellationError()
                    }
                    source.recoveryResolvedAt = Date()
                    source.updatedAt = Date()
                    do {
                        try await self.store.save(source)
                    } catch {
                        DebugLogger.shared.log("Record Again source resolution failed; previous audio remains recoverable: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))")
                    }
                }
            }
            guard self.startReservation == reservation,
                  self.operationGeneration == generation, !Task.isCancelled
            else {
                throw CancellationError()
            }
            Task { @MainActor [weak self] in await self?.sweepExpiredAudio() }
            self.beginLocationCapture(for: session, generation: generation,
                                      mayAskForAccess: configuration.mayAskForLocationAccess != false)
            self.scheduleCalendarMatch(for: session)
            self.onRecordingStarted?()
            return session
        } catch {
            MeetingTimelineTrace.shared?.record("meeting_start_failed", fields: ["sessionID": session.id.uuidString])
            await MeetingTimelineTrace.shared?.finish()
            await self.tearDownLiveTranscription()
            await self.capture.discardPreparedInput(sessionID: session.id)
            if self.operationGeneration != generation {
                if captureStarted {
                    _ = try? await self.capture.stop(sessionID: session.id)
                }
                throw error
            }
            if captureStarted {
                do {
                    let stopResult = try await self.capture.stop(sessionID: session.id)
                    Self.apply(stopResult, to: &session)
                } catch let stopError {
                    if let partialResult = Self.partialStopResult(from: stopError) {
                        Self.apply(partialResult, to: &session)
                    } else {
                        await self.capture.shutdownForTermination()
                        session.endedAt = session.endedAt ?? Date()
                    }
                }
            }
            if let latestSession = self.activeSession, latestSession.id == session.id {
                session.events = latestSession.events
                session.notes = latestSession.notes
            }
            let hadRetainedPCM = self.retainedPCMDelivery != nil
            await self.finishMemoryCheckpointDrain(sessionID: session.id)
            if hadRetainedPCM { await self.flushQueuedPersistence() }
            self.mergeLatestMemoryCheckpoint(into: &session)
            let hasRecoverableAudio = Self.hasRecoverableAudio(session)
            let failureDomain: MeetingFailureDomain = captureStarted
                ? .persistence
                : (captureStartAttempted ? .capture : .persistence)
            let failure = Self.failure(
                from: error,
                domain: failureDomain,
                recoverable: hasRecoverableAudio
            )
            session.state = .failed
            session.failures.append(failure)
            session.updatedAt = Date()
            await self.flushQueuedPersistence()
            await self.saveCarryingLiveNotes(&session, logging: "start_failed")
            self.activeSession = hasRecoverableAudio ? session : nil
            self.trackHealth = hasRecoverableAudio
                ? Dictionary(uniqueKeysWithValues: session.audioTracks.map { ($0.kind, $0.health) })
                : [:]
            self.captureGeneration = nil
            self.degradeReason = nil
            self.operationGeneration = nil
            self.send(.fail(session.id, failure))
            await self.releaseActivityLease()
            if let passiveOffer,
               self.startReservation == reservation,
               self.terminationTask == nil,
               !hasRecoverableAudio,
               self.activeSession == nil
            {
                self.activeSession = passiveOffer
                self.trackHealth = Dictionary(uniqueKeysWithValues: passiveOffer.audioTracks.map { ($0.kind, $0.health) })
                if passiveOffer.state == .interrupted {
                    self.send(.interrupt(passiveOffer.id))
                } else {
                    self.send(.fail(passiveOffer.id, passiveOffer.failures.last ?? failure))
                }
            }
            throw error
        }
    }

    private var hasBlockingActivityTaskExceptStart: Bool {
        self.stopTask != nil || self.interruptionTask != nil || self.terminationTask != nil || self.retryTask != nil
    }

    @discardableResult
    func stopAndTranscribe(expiredKeepAliveSeconds: Int? = nil) async throws -> MeetingSession {
        // Close metadata publication before Stop takes any full session snapshot.
        self.locationTask?.cancel()
        if let stopTask = self.stopTask { return try await stopTask.value }
        let processingFailureCodesBefore = self.processingFailureCodesLogged
        let processingFailuresReportedBefore = self.processingFailuresReported
        do {
            guard let session = self.activeSession else { throw MeetingCoordinatorError.noActiveMeeting }
            guard self.interruptionTask == nil, self.terminationTask == nil else {
                throw MeetingCoordinatorError.activityInProgress
            }
            guard [.preparing, .recording, .recordingDegraded, .stopping].contains(session.state),
                  let generation = self.operationGeneration
            else { throw MeetingCoordinatorError.activityInProgress }
            // Before the stop takes its snapshot, so the reason is saved with the end it explains.
            if let expiredKeepAliveSeconds { self.activeSession?.expiredKeepAliveSeconds = expiredKeepAliveSeconds }

            let task = Task { @MainActor [weak self] () throws -> MeetingSession in
                guard let self else { throw MeetingCoordinatorError.noActiveMeeting }
                return try await self.performStopAndTranscribe(generation: generation)
            }
            self.stopTask = task
            self.stopSessionID = session.id
            do {
                let session = try await task.value
                self.stopTask = nil
                self.stopSessionID = nil
                defer { self.continueWaitingProcessing() }
                guard let renamed = await self.finishPipelineTitleEdit(), renamed.id == session.id else { return session }
                return renamed
            } catch {
                let yielded = self.yieldedSession(session.id, error: error)
                self.stopTask = nil
                self.stopSessionID = nil
                defer { self.continueWaitingProcessing() }
                _ = await self.finishPipelineTitleEdit()
                if let yielded { return yielded }
                throw error
            }
        } catch {
            self.logFailure(
                .stop,
                error,
                logs: self.processingFailureCodesLogged == processingFailureCodesBefore,
                reports: self.processingFailuresReported == processingFailuresReportedBefore
            )
            throw error
        }
    }

    @discardableResult
    func retryProcessing() async throws -> MeetingSession {
        guard let activeSession else { throw MeetingCoordinatorError.noRecoverableAudio }
        return try await self.retryProcessing(sessionID: activeSession.id)
    }

    @discardableResult
    func retryProcessing(sessionID: MeetingSessionID, languageCode: String? = nil) async throws -> MeetingSession {
        try await self.retryProcessing(sessionID: sessionID, languageCode: languageCode, restarting: false)
    }

    /// Explicitly discards only retained inference working state. The existing retry task owns
    /// the whole transition, so recording, deletion and another retry cannot race this reset.
    @discardableResult
    func restartProcessing(sessionID: MeetingSessionID) async throws -> MeetingSession {
        try await self.retryProcessing(sessionID: sessionID, languageCode: nil, restarting: true)
    }

    private func retryProcessing(sessionID: MeetingSessionID, languageCode: String?, restarting: Bool) async throws -> MeetingSession {
        let processingFailureCodesBefore = self.processingFailureCodesLogged
        let processingFailuresReportedBefore = self.processingFailuresReported
        do {
            guard self.retryTask == nil else { throw MeetingCoordinatorError.activityInProgress }
            let task = Task { @MainActor [weak self] () throws -> MeetingSession in
                guard let self else { throw MeetingCoordinatorError.noActiveMeeting }
                do {
                    return try await self.performRetryProcessing(sessionID: sessionID, languageCode: languageCode, restarting: restarting)
                } catch let failure as MeetingRetainedProcessingCheckpoint.Failure where !restarting && failure != .unavailable {
                    // Like the parent's stale checkpoint.json, a saved step that cannot be resumed is
                    // discarded once and processing starts again from the retained audio. With no saved
                    // working state the refusal is not about a checkpoint and stays visible.
                    try Task.checkCancellation()
                    guard self.terminationTask == nil,
                          let session = try await self.store.load(id: sessionID),
                          session.audioStorageMode == .retainedFiles, session.retention.audioDeletedAt == nil,
                          let directory = try await self.store.existingSessionDirectory(for: sessionID),
                          (try? MeetingRetainedProcessingCheckpoint.hasWorkingState(in: directory)) == true
                    else { throw failure }
                    self.processingLogger("Meeting processing restarted session=\(sessionID) reason=staleCheckpoint failure=\(failure)")
                    return try await self.performRetryProcessing(sessionID: sessionID, languageCode: languageCode, restarting: true)
                }
            }
            self.retryTask = task
            self.retrySessionID = sessionID
            do {
                let session = try await task.value
                self.retryTask = nil
                self.retrySessionID = nil
                defer { self.continueWaitingProcessing() }
                guard let renamed = await self.finishPipelineTitleEdit(), renamed.id == session.id else { return session }
                return renamed
            } catch {
                let yielded = self.yieldedSession(sessionID, error: error)
                self.retryTask = nil
                self.retrySessionID = nil
                defer { self.continueWaitingProcessing() }
                _ = await self.finishPipelineTitleEdit()
                if let yielded { return yielded }
                throw error
            }
        } catch {
            self.logFailure(
                .retry,
                error,
                " session=\(sessionID) restarting=\(restarting) languageChange=\(languageCode != nil)",
                logs: self.processingFailureCodesLogged == processingFailureCodesBefore,
                reports: self.processingFailuresReported == processingFailuresReportedBefore
            )
            throw error
        }
    }

    private func performRetryProcessing(sessionID: MeetingSessionID, languageCode: String?, restarting: Bool) async throws -> MeetingSession {
        let requestedLanguage: String?
        if let languageCode {
            guard let code = MeetingRetranscriptionLanguage.canonicalCode(languageCode) else {
                throw MeetingCoordinatorError.unsupportedRetranscriptionLanguage
            }
            requestedLanguage = code
        } else {
            requestedLanguage = nil
        }
        await self.ensureRestored()
        guard self.stopTask == nil,
              self.interruptionTask == nil,
              self.terminationTask == nil,
              !self.isProcessing,
              !self.isRecording,
              !self.isDeleting,
              self.startReservation == nil
        else { throw MeetingCoordinatorError.activityInProgress }
        guard !self.isMutatingSession else { throw MeetingCoordinatorError.maintenanceInProgress }

        if self.activeSession?.id == sessionID {
            guard let session = self.activeSession, session.hasRetryableAudio else {
                throw MeetingCoordinatorError.noRecoverableAudio
            }
            try await self.resetRetainedCheckpointIfRequested(session: session, requestedLanguage: requestedLanguage, restarting: restarting)
            let priorLanguage = session.retainedCompletedLanguage
            let retainedLanguage = priorLanguage ?? session.languageCode
            let hadVisibleTranscript = priorLanguage != nil
            var prepared = session
            prepared.languageCode = retainedLanguage
            self.applyPipelineTitleEdit(to: &prepared)
            self.activeSession = prepared
            return try await self.beginProcessingRetry(
                prepared,
                retainedLanguage: retainedLanguage,
                hadVisibleTranscript: hadVisibleTranscript,
                requestedLanguageCode: requestedLanguage ?? session.languageCode
            )
        }

        if let offer = self.activeSession {
            guard offer.state == .interrupted || offer.state == .failed else {
                throw MeetingCoordinatorError.activityInProgress
            }
        }

        guard let session = try await self.store.load(id: sessionID) else {
            throw MeetingCoordinatorError.noActiveMeeting
        }
        // Re-validate: another operation may have started while we awaited the load above.
        guard self.stopTask == nil,
              self.interruptionTask == nil,
              self.terminationTask == nil,
              !self.isProcessing,
              !self.isRecording,
              !self.isDeleting,
              self.startReservation == nil
        else { throw MeetingCoordinatorError.activityInProgress }
        guard !self.isMutatingSession else { throw MeetingCoordinatorError.maintenanceInProgress }
        guard session.hasRetryableAudio else { throw MeetingCoordinatorError.noRecoverableAudio }
        try await self.resetRetainedCheckpointIfRequested(session: session, requestedLanguage: requestedLanguage, restarting: restarting)

        // Acquire before displacing/adopting so a throw here never strands activeSession mid-transition.
        if self.activityLease == nil {
            self.activityLease = try await self.audioArbiter.acquireMeetingCapture()
        }

        // Target is valid — only now displace the passive recovery offer it replaces.
        if var offer = self.activeSession {
            guard offer.state == .interrupted || offer.state == .failed else {
                throw MeetingCoordinatorError.activityInProgress
            }
            if !self.waitingProcessing.contains(offer.id), !Self.keepsDisplacedOffer { offer.recoveryResolvedAt = Date() }
            offer.updatedAt = Date()
            await self.save(offer, logging: "retry_resolve_offer")
            Task { @MainActor [weak self] in await self?.sweepExpiredAudio() }
            guard self.terminationTask == nil else { throw MeetingCoordinatorError.activityInProgress }
            self.activeSession = nil
            self.trackHealth = [:]
            self.send(.reset)
        }

        let priorLanguage = session.retainedCompletedLanguage
        let retainedLanguage = priorLanguage ?? session.languageCode
        let hadVisibleTranscript = priorLanguage != nil
        var prepared = session
        prepared.languageCode = retainedLanguage
        self.applyPipelineTitleEdit(to: &prepared)
        self.activeSession = prepared
        self.trackHealth = Dictionary(uniqueKeysWithValues: prepared.audioTracks.map { ($0.kind, $0.health) })
        return try await self.beginProcessingRetry(
            prepared,
            retainedLanguage: retainedLanguage,
            hadVisibleTranscript: hadVisibleTranscript,
            requestedLanguageCode: requestedLanguage ?? session.languageCode
        )
    }

    private func resetRetainedCheckpointIfRequested(session: MeetingSession, requestedLanguage: String?, restarting: Bool) async throws {
        // A different language cannot resume inference pinned to the old configuration.
        // Keep the saved transcript and audio; only the admitted retry owns this reset.
        guard restarting || requestedLanguage != nil else { return }
        guard session.audioStorageMode == .retainedFiles, session.retention.audioDeletedAt == nil,
              let directory = try await self.store.existingSessionDirectory(for: session.id) else {
            throw MeetingCoordinatorError.noRecoverableAudio
        }
        try Task.checkCancellation()
        guard self.terminationTask == nil, !self.isDeleting, !self.isRecording, !self.isProcessing else {
            throw MeetingCoordinatorError.activityInProgress
        }
        let reset = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            if !restarting, let requestedLanguage {
                let checkpoint = MeetingRetainedProcessingCheckpoint(sessionDirectory: directory)
                let inferenceLanguage = (try? checkpoint.retainedLanguageCode(session: session))
                    ?? session.processingAttempts.last(where: { $0.languageCode != nil })?.languageCode
                    ?? session.languageCode
                // Failed/cancelled language changes restore the old visible transcript but keep
                // the new inference pin. Resume that attempt, or reset when its language changes.
                guard requestedLanguage != inferenceLanguage else { return }
            }
            try Task.checkCancellation()
            try MeetingRetainedProcessingCheckpoint.remove(in: directory)
            let legacyCheckpoint = directory.appendingPathComponent("checkpoint.json")
            if FileManager.default.fileExists(atPath: legacyCheckpoint.path) {
                try FileManager.default.removeItem(at: legacyCheckpoint)
            }
        }
        try await withTaskCancellationHandler { try await reset.value } onCancel: { reset.cancel() }
        try Task.checkCancellation()
        guard self.terminationTask == nil else { throw CancellationError() }
    }

    /// Puts back the transcript that was already stored. A failed language change must not leave
    /// that transcript labeled with the language that did not finish, or hide it behind the failure screen.
    private func restoreStoredTranscript(_ session: inout MeetingSession, from inputSession: MeetingSession) {
        session.title = inputSession.title
        session.defaultTitleBase = inputSession.defaultTitleBase
        session.automaticTitle = inputSession.automaticTitle
        session.generatedTitle = inputSession.generatedTitle
        session.speakers = inputSession.speakers
        session.speakerLabelsEnabled = inputSession.speakerLabelsEnabled
        session.transcriptSegments = inputSession.transcriptSegments
        session.postProcessing = inputSession.postProcessing
        session.transcriptCoverageGaps = inputSession.transcriptCoverageGaps
        session.events.removeAll { $0.kind == .transcriptCoverageIncomplete }
        session.events.append(contentsOf: inputSession.events.filter { $0.kind == .transcriptCoverageIncomplete })
        session.resultSidecarReference = inputSession.resultSidecarReference
        session.transcriptIsComplete = inputSession.transcriptIsComplete
        session.transcriptTimeDomain = inputSession.transcriptTimeDomain
        session.transcriptPresentationOrigin = inputSession.transcriptPresentationOrigin
    }

    /// Puts the pre-retry language back. Legacy meetings may have no attempt language at all, so the
    /// session language from before this run is the one that still labels the stored transcript.
    private func restoreRetainedLanguage(_ session: inout MeetingSession, retainedLanguage: String) {
        guard retainedLanguage != session.languageCode else { return }
        session.languageCode = retainedLanguage
    }

    private func publishRetryOutcome(_ session: MeetingSession, failure: MeetingSessionFailure?) {
        self.operationGeneration = nil
        if session.state == .completed {
            self.activeSession = nil
            self.latestCompletedSession = session
            self.send(.restoreResult(session.id))
            // Notes typed while retranscribing were held back for a finish that did not come.
            self.send(.edit(session.id))
        } else if session.state == .interrupted {
            self.activeSession = session
            self.send(.interrupt(session.id))
        } else if let failure {
            self.activeSession = session
            self.send(.fail(session.id, failure))
        }
    }

    private func beginProcessingRetry(
        _ inputSession: MeetingSession,
        retainedLanguage: String,
        hadVisibleTranscript: Bool,
        requestedLanguageCode: String
    ) async throws -> MeetingSession {
        var session = inputSession
        if self.activityLease == nil {
            self.activityLease = try await self.audioArbiter.acquireMeetingCapture()
        }
        let generation = UUID()
        self.captureStopHandoff = nil
        self.operationGeneration = generation
        session.state = .processing
        self.state = .processing(session.id, .pending)
        self.waitingProcessing.remove(session.id)
        // Close out zombie attempts left behind by a previous crash before starting a fresh one.
        let closedAt = Date()
        for index in session.processingAttempts.indices where session.processingAttempts[index].completedAt == nil {
            session.processingAttempts[index].completedAt = closedAt
            session.processingAttempts[index].errorCode = session.processingAttempts[index].errorCode ?? "interrupted"
        }
        // Asked for again: an earlier dismissal no longer lets retention delete the audio if this run fails.
        session.recoveryResolvedAt = nil
        // Record the language on the new attempt before the first save. A language change
        // otherwise leaves only the previous attempt's language, and persistence rejects the session.
        var attempt = Self.pendingProcessingAttempt()
        attempt.languageCode = requestedLanguageCode
        attempt.retainedTranscriptLanguageCode = hadVisibleTranscript ? retainedLanguage : nil
        session.processingAttempts.append(attempt)
        session.updatedAt = Date()
        self.applyPipelineTitleEdit(to: &session)
        self.activeSession = session
        await self.savePipelineCopy(&session, logging: "retry_begin")
        // Processing regenerates the transcript; only clear the undo stack once retry actually
        // proceeds so a lease/save failure above leaves the prior correction undoable.
        self.correctionUndoStacks[session.id] = nil
        return try await self.process(
            session,
            generation: generation,
            retainedLanguage: retainedLanguage,
            hadVisibleTranscript: hadVisibleTranscript,
            replacingResult: inputSession.state == .completed || hadVisibleTranscript || inputSession.processingAttempts.contains {
                $0.stage == .completed && $0.completedAt != nil && $0.errorCode == nil
            },
            requestedLanguageCode: requestedLanguageCode
        )
    }

    func deleteSession(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership? = nil,
                       validating: (@Sendable (MeetingSession) throws -> Void)? = nil) async throws {
        await self.ensureRestored()
        guard !self.isMutatingSession else { throw MeetingCoordinatorError.maintenanceInProgress }
        // Work on another meeting never holds this one.
        guard !self.ownsEverySession, !self.isDeleting, !self.isOwnedByActivity(id)
        else { throw MeetingCoordinatorError.activityInProgress }
        self.isDeleting = true
        defer { self.isDeleting = false }
        await self.flushQueuedPersistence()
        await self.audioCompaction?.remove(id)
        try Task.checkCancellation()
        // Re-check: the flush await gives a racing operation a window to start.
        guard !self.ownsEverySession, !self.isOwnedByActivity(id) else { throw MeetingCoordinatorError.activityInProgress }
        guard !self.isMutatingSession else { throw MeetingCoordinatorError.maintenanceInProgress }
        if let validating {
            guard let expectedOwnership else { throw CocoaError(.featureUnsupported) }
            try await self.store.delete(id: id, expectedOwnership: expectedOwnership, validating: validating)
        } else if let expectedOwnership { try await self.store.delete(id: id, expectedOwnership: expectedOwnership) }
        else { try await self.store.delete(id: id) }
        // Receipt-driven removal can target older history without changing the
        // current recording state. Reuse the existing retention refresh signal.
        self.retentionSweepRevision &+= 1
        self.correctionUndoStacks[id] = nil
        if self.refusedPipelineTitleID == id { self.refusedPipelineTitleID = nil }
        self.addressBackfill?.remove(id)
        self.waitingProcessing.remove(id)
        if self.activeSession?.id == id {
            self.activeSession = nil
            self.trackHealth = [:]
            self.send(.reset)
        }
        if self.latestCompletedSession?.id == id {
            self.latestCompletedSession = nil
            if self.state == .completed(id) {
                self.send(.reset)
            }
        }
        // The deleted meeting may have been the offer the queue waited behind.
        self.continueWaitingProcessing()
    }

    @discardableResult
    func recordAgain(
        from sourceID: MeetingSessionID,
        configuration: MeetingCaptureConfiguration
    ) async throws -> MeetingSession {
        await self.ensureRestored()
        await self.yieldProcessingToRecording()
        guard !self.hasBlockingActivityTask,
              !self.isProcessing,
              !self.isRecording,
              !self.isDeleting
        else { throw MeetingCoordinatorError.activityInProgress }
        guard !self.isMutatingSession else { throw MeetingCoordinatorError.maintenanceInProgress }
        if let snapshot = self.activeSession, snapshot.id == sourceID {
            guard snapshot.state == .interrupted || snapshot.state == .failed else {
                throw MeetingCoordinatorError.activityInProgress
            }
            return try await self.recordAgainFromActiveOffer(snapshot, configuration: configuration)
        }
        return try await self.recordAgainFromHistory(sourceID: sourceID, configuration: configuration)
    }

    private func recordAgainFromActiveOffer(
        _ snapshot: MeetingSession,
        configuration: MeetingCaptureConfiguration
    ) async throws -> MeetingSession {
        return try await self.startRecording(
            configuration: configuration, passiveOffer: snapshot, resolvingSourceID: snapshot.id
        )
    }

    private func recordAgainFromHistory(
        sourceID: MeetingSessionID,
        configuration: MeetingCaptureConfiguration
    ) async throws -> MeetingSession {
        return try await self.startRecording(
            configuration: configuration, passiveOffer: nil, resolvingSourceID: sourceID
        )
    }

    // MARK: - Transcript corrections

    /// Gate → resolve → guard → mutate copy → save → commit (inverse pushed only after save).
    /// Active-slot targets also check the generations: closes the `.preparing` window that
    /// `!isProcessing && !isRecording` alone would miss.
    /// Capture, Stop and a retry own only their meeting, so the others stay editable meanwhile.
    private func assertSafeToMutate(sessionID: MeetingSessionID) throws {
        guard !self.ownsEverySession, !self.isDeleting, !self.isOwnedByActivity(sessionID)
        else { throw MeetingCoordinatorError.activityInProgress }
    }

    /// A queued transcription replaces the text and its speakers, so a correction made now would be lost.
    /// The title, notes and calendar link are kept and stay editable.
    private func assertSafeToCorrect(sessionID: MeetingSessionID) throws {
        try self.assertSafeToMutate(sessionID: sessionID)
        guard !self.waitingProcessing.contains(sessionID) else { throw MeetingCoordinatorError.activityInProgress }
    }

    /// Starting a recording, interruption and termination may rewrite any meeting's state.
    private var ownsEverySession: Bool {
        self.startReservation != nil || self.interruptionTask != nil || self.terminationTask != nil
    }

    private func isOwnedByActivity(_ sessionID: MeetingSessionID) -> Bool {
        self.isPipelineSession(sessionID) || self.isHeldByCaptureOrProcessing(sessionID)
    }

    private func isHeldByCaptureOrProcessing(_ sessionID: MeetingSessionID) -> Bool {
        if self.activeSession?.id == sessionID {
            return self.captureGeneration != nil || self.operationGeneration != nil
        }
        if self.isProcessing, case let .processing(processingID, _) = self.state { return processingID == sessionID }
        return false
    }

    private func performCorrection(
        sessionID: MeetingSessionID,
        expectedOwnership: MeetingProfileOwnership? = nil,
        mutate: (inout MeetingSession) throws -> TranscriptCorrection
    ) async throws -> MeetingSession {
        guard !self.isMutatingSession else { throw MeetingCoordinatorError.activityInProgress }
        self.isMutatingSession = true
        defer { self.releaseMutationGate() }

        await self.ensureRestored()
        await self.flushQueuedPersistence()

        var target = try await self.resolveSession(sessionID)

        // Re-check after the awaits above: another operation may have started while we waited.
        try self.assertSafeToCorrect(sessionID: sessionID)
        try Task.checkCancellation()
        try Self.validateCorrectionOwnership(target, expected: expectedOwnership)

        let before = target
        let sourceOwnership = Self.correctionOwnership(before)
        var inverse = try mutate(&target)
        guard target != before else { return target }
        // Speaker identity/attribution changes preserve recognized text. Only actual text
        // changes own privacy preparation and publication, including edits after a cold launch.
        if target.piiRedactionEnabled == true, inverse.requiresTranscriptPrivacyPublication {
            target = try await self.redactedTranscriptCorrection(target, rows: inverse.correctedWordRows)
            inverse = inverse.including(rowsHiddenBetween: before, and: target)
        }
        try Task.checkCancellation()
        try self.assertSafeToCorrect(sessionID: sessionID)
        try Self.validateCorrectionOwnership(target, expected: expectedOwnership)
        try await self.store.save(target)

        var stack = self.correctionUndoStacks[sessionID] ?? []
        stack.append(OwnedTranscriptCorrection(ownership: sourceOwnership, correction: inverse))
        if stack.count > Self.correctionUndoStackCap {
            stack.removeFirst(stack.count - Self.correctionUndoStackCap)
        }
        self.correctionUndoStacks[sessionID] = stack

        self.refreshSlots(with: target)
        self.send(.edit(sessionID))
        return target
    }

    /// The mutation gate keeps corrections serial while the exact chosen privacy capability
    /// prepares and admits text. Termination can still invalidate this owner during an await.
    private func redactedTranscriptCorrection(
        _ session: MeetingSession, rows: Set<MeetingTranscriptSegmentID>? = nil
    ) async throws -> MeetingSession {
        guard !self.isPrivacyModelHeldBack else { throw MeetingCoordinatorError.activityInProgress }
        guard let redactor = try self.redactorProvider() else { throw MeetingPrivacyPublicationError.redactorUnavailable }
        let identity = redactor.checkpointIdentity
        try Task.checkCancellation()
        try await redactor.prepareForMeeting()
        try Task.checkCancellation()
        guard redactor.checkpointIdentity == identity else {
            throw MeetingRetainedProcessingCheckpoint.Failure.changedConfiguration
        }
        try self.assertSafeToMutate(sessionID: session.id)
        let safe = if let rows {
            try await MeetingTranscriptPrivacyPolicy.redactedRows(rows, of: session, using: redactor)
        } else {
            try await MeetingTranscriptPrivacyPolicy.redactedCopy(
                session: session, using: redactor, preservingPublicationArtifacts: true)
        }
        try Task.checkCancellation()
        guard redactor.checkpointIdentity == identity else {
            throw MeetingRetainedProcessingCheckpoint.Failure.changedConfiguration
        }
        try self.assertSafeToMutate(sessionID: session.id)
        return safe
    }

    private func resolveSession(_ id: MeetingSessionID) async throws -> MeetingSession {
        if let active = self.activeSession, active.id == id { return active }
        if let completed = self.latestCompletedSession, completed.id == id { return completed }
        if let loaded = try await self.store.loadTranscript(id: id) { return loaded }
        throw MeetingCoordinatorError.noActiveMeeting
    }

    private func refreshSlots(with session: MeetingSession) {
        if self.activeSession?.id == session.id { self.activeSession = session }
        if self.latestCompletedSession?.id == session.id { self.latestCompletedSession = session }
    }

    private static func correctionOwnership(_ session: MeetingSession) -> MeetingProfileOwnership? {
        // A facade never exposes an ownerless account manifest. Only actual guest mode may
        // normalize its legacy nil owner; synthetic/custom stores keep nil compatibility.
        session.profileOwnership ?? (PrivateProfileStorage.current.isGuest ? .guest : nil)
    }

    private static func validateCorrectionOwnership(_ session: MeetingSession, expected: MeetingProfileOwnership?) throws {
        guard expected == nil || self.correctionOwnership(session) == expected else { throw AccountError.staleOperation }
    }

    /// Words corrected in place leave the revision alone, so a screen where they can change passes the text it was opened with.
    @discardableResult
    func editTranscriptText(sessionID: MeetingSessionID, segmentID: MeetingTranscriptSegmentID, text: String, expectedRevision: Int, expectedText: String? = nil, expectedOwnership: MeetingProfileOwnership? = nil) async throws -> MeetingSession {
        try await self.performCorrection(sessionID: sessionID, expectedOwnership: expectedOwnership) { session in
            guard let index = session.transcriptSegments.firstIndex(where: { $0.id == segmentID }) else {
                throw MeetingDomainError.segmentNotFound
            }
            let previous = session.transcriptSegments[index]
            guard previous.revision == expectedRevision, expectedText == nil || previous.text == expectedText
            else { throw MeetingDomainError.staleTranscriptEdit }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw MeetingDomainError.emptyTranscriptText }
            let inverse = TranscriptCorrection.editText(
                segmentID: segmentID,
                previousText: previous.$text,
                previousOriginalText: previous.originalText,
                previousHeardText: previous.heardText,
                previousUserTextEdited: previous.isUserTextEdited,
                previousPrivacyReplacement: previous.containsPrivacyReplacement,
                previousRevision: previous.revision
            )
            guard trimmed != previous.text else { return inverse }
            session.transcriptSegments[index].originalText = previous.originalText ?? previous.heardText ?? previous.$text.saved
            session.transcriptSegments[index].heardText = nil
            session.transcriptSegments[index].isUserTextEdited = true
            session.transcriptSegments[index].text = trimmed
            session.transcriptSegments[index].revision += 1
            session.updatedAt = Date()
            return inverse
        }
    }

    /// Corrects words in several rows as one step: all of them or none, one save and one undo. Only
    /// the spelling of what was said changes, so the rows keep their speaker evidence and revision,
    /// and the recognized wording stays beside them.
    @discardableResult
    func correctTranscriptWords(
        sessionID: MeetingSessionID, edits: [MeetingTranscriptWordEdit], expectedOwnership: MeetingProfileOwnership? = nil
    ) async throws -> MeetingSession {
        try await self.performCorrection(sessionID: sessionID, expectedOwnership: expectedOwnership) { session in
            let indices = Dictionary(uniqueKeysWithValues: session.transcriptSegments.enumerated().map { ($0.element.id, $0.offset) })
            var previous: [RowWords] = []
            for edit in edits {
                guard let index = indices[edit.segmentID] else { throw MeetingDomainError.segmentNotFound }
                let row = session.transcriptSegments[index]
                // Speaker changes leave the wording alone, so the text itself tells whether the edit is still current.
                guard row.text == edit.expectedText else { throw MeetingDomainError.staleTranscriptEdit }
                guard row.text != edit.text else { continue }
                previous.append(RowWords(row))
                session.transcriptSegments[index].correctWords(edit.text)
            }
            // A word may move to the row where it begins, but a correction never erases speech.
            guard previous.isEmpty || edits.contains(where: { !$0.text.allSatisfy(\.isWhitespace) }) else {
                throw MeetingDomainError.emptyTranscriptText
            }
            if !previous.isEmpty { session.updatedAt = Date() }
            return .words(previous)
        }
    }

    @discardableResult
    func renameSpeaker(sessionID: MeetingSessionID, speakerID: SessionSpeakerID, to displayName: String, expectedOwnership: MeetingProfileOwnership? = nil) async throws -> MeetingSession {
        try await self.performCorrection(sessionID: sessionID, expectedOwnership: expectedOwnership) { session in
            let previous = session.speakers.first(where: { $0.id == speakerID })
            try session.renameSpeaker(id: speakerID, to: displayName)
            return .rename(speakerID: speakerID, previousName: previous?.displayName ?? "",
                           previousGeneratedNumber: previous?.generatedParticipantNumber,
                           previousCustomDisplayName: previous?.usesCustomDisplayName)
        }
    }

    @discardableResult
    func renameSpeakers(sessionID: MeetingSessionID, names: [SessionSpeakerID: String], expectedOwnership: MeetingProfileOwnership? = nil) async throws -> MeetingSession {
        try await self.performCorrection(sessionID: sessionID, expectedOwnership: expectedOwnership) { session in
            var applied: [(speakerID: SessionSpeakerID, previousName: String, previousGeneratedNumber: Int?, previousCustomDisplayName: Bool?)] = []
            for (speakerID, name) in names {
                guard let existing = session.speakers.first(where: { $0.id == speakerID }),
                      existing.mergedIntoSpeakerID == nil else { continue }
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed != existing.displayName else { continue }
                try session.renameSpeaker(id: speakerID, to: trimmed)
                applied.append((speakerID, existing.displayName, existing.generatedParticipantNumber, existing.usesCustomDisplayName))
            }
            return .renameBatch(applied)
        }
    }

    /// Changes only this meeting's participant roster. It never enrolls a voice or changes
    /// a transcript member's native evidence, wording or participant identity.
    @discardableResult
    func setLocalUserSpeaker(
        sessionID: MeetingSessionID,
        speakerID: SessionSpeakerID?,
        expectedOwnership: MeetingProfileOwnership? = nil
    ) async throws -> MeetingSession {
        // This explicit user operation deliberately renumbers generated labels using its
        // own interface snapshot, independently of background attempts' frozen templates.
        let speakerNameFormat = AppLocalization.text("Speaker %lld")
        return try await self.performCorrection(sessionID: sessionID, expectedOwnership: expectedOwnership) { session in
            let previous = session.speakers.map { speaker in
                (speakerID: speaker.id, previousIsLocalUser: speaker.isLocalUser,
                 previousName: speaker.displayName, previousGeneratedNumber: speaker.generatedParticipantNumber,
                 previousCustomDisplayName: speaker.usesCustomDisplayName,
                 previousIdentityIsProvisional: speaker.identityIsProvisional)
            }
            try session.setLocalUserSpeaker(id: speakerID, speakerNameFormat: speakerNameFormat)
            return .localUserRole(previous)
        }
    }

    @discardableResult
    func editSpeakers(sessionID: MeetingSessionID, edits: MeetingSpeakerEdits, expectedOwnership: MeetingProfileOwnership? = nil) async throws -> MeetingSession {
        try await self.performCorrection(sessionID: sessionID, expectedOwnership: expectedOwnership) { session in
            let merges = try edits.resolvedMerges()
            let previousSpeakers = session.speakers
            let assignments = session.transcriptSegments.compactMap { segment -> SpeakerAssignmentCorrection? in
                guard let speakerID = segment.speakerID, merges[speakerID] != nil else { return nil }
                return SpeakerAssignmentCorrection(segment)
            }
            try session.apply(edits)
            return .speakerEdits(previousSpeakers: previousSpeakers, assignments: assignments)
        }
    }

    @discardableResult
    func reassignSegment(
        sessionID: MeetingSessionID,
        segmentID: MeetingTranscriptSegmentID,
        to speakerID: SessionSpeakerID,
        expectedOwnership: MeetingProfileOwnership? = nil
    ) async throws -> MeetingSession {
        try await self.reassignSegments(sessionID: sessionID, segmentIDs: [segmentID], to: speakerID, expectedOwnership: expectedOwnership)
    }

    /// A readable paragraph can contain several native members. One participant choice owns
    /// one atomic save and inverse, even when the user explicitly selects several members.
    @discardableResult
    func reassignSegments(
        sessionID: MeetingSessionID,
        segmentIDs: [MeetingTranscriptSegmentID],
        to speakerID: SessionSpeakerID,
        expectedOwnership: MeetingProfileOwnership? = nil
    ) async throws -> MeetingSession {
        try await self.performCorrection(sessionID: sessionID, expectedOwnership: expectedOwnership) { session in
            let presentations = segmentIDs.isEmpty ? [:] : MeetingTranscriptExporter.speakerPresentations(in: session)
            let previous = try session.reassignSegments(ids: segmentIDs, to: speakerID) {
                presentations[$0]?.participantID.map { $0 != speakerID } == true
            }
            return .reassign(previous.map(SpeakerAssignmentCorrection.init))
        }
    }

    @discardableResult
    func nameUnknownSegment(
        sessionID: MeetingSessionID,
        segmentID: MeetingTranscriptSegmentID,
        displayName: String,
        expectedOwnership: MeetingProfileOwnership? = nil
    ) async throws -> MeetingSession {
        try await self.performCorrection(sessionID: sessionID, expectedOwnership: expectedOwnership) { session in
            guard let segment = session.transcriptSegments.first(where: { $0.id == segmentID }) else {
                throw MeetingDomainError.segmentNotFound
            }
            let speakerID = try session.nameUnknownSegment(id: segmentID, displayName: displayName)
            return .nameUnknown(
                segmentID: segmentID,
                createdSpeakerID: speakerID,
                previousOverlap: segment.overlap,
                previousAttributionState: segment.attributionState,
                previousSpeakerAttribution: segment.speakerAttribution,
                previousLegacyInference: segment.speakerAttributionInference,
                previousUserSpeakerAssigned: segment.isUserSpeakerAssigned,
                previousRevision: segment.revision
            )
        }
    }

    /// Pichi: a phrase of one paragraph can cover several stored words. They are saved and undone together.
    @discardableResult
    func editTranscriptTexts(
        sessionID: MeetingSessionID,
        edits: [MeetingTranscriptTextEdit],
        shownUnder speakerID: SessionSpeakerID? = nil,
        expectedOwnership: MeetingProfileOwnership? = nil
    ) async throws -> MeetingSession {
        try await self.performCorrection(sessionID: sessionID, expectedOwnership: expectedOwnership) { session in
            try .editTexts(previous: session.apply(edits, shownUnder: speakerID))
        }
    }

    /// Pichi: names the unknown speaker of a whole paragraph.
    @discardableResult
    func nameUnknownSegments(
        sessionID: MeetingSessionID,
        segmentIDs: [MeetingTranscriptSegmentID],
        displayName: String,
        speakerID: SessionSpeakerID = UUID(),
        expectedOwnership: MeetingProfileOwnership? = nil
    ) async throws -> MeetingSession {
        try await self.performCorrection(sessionID: sessionID, expectedOwnership: expectedOwnership) { session in
            let previous = try session.nameUnknownSegments(ids: segmentIDs, displayName: displayName, speakerID: speakerID)
            return .nameUnknowns(previous: previous, createdSpeakerID: speakerID)
        }
    }

    @discardableResult
    func mergeSpeakers(sessionID: MeetingSessionID, source: SessionSpeakerID, into targetID: SessionSpeakerID, expectedOwnership: MeetingProfileOwnership? = nil) async throws -> MeetingSession {
        try await self.performCorrection(sessionID: sessionID, expectedOwnership: expectedOwnership) { session in
            let movedSegments = session.transcriptSegments
                .filter { $0.speakerID == source }
                .map { (id: $0.id, previousRevision: $0.revision, previousSpeakerAttribution: $0.speakerAttribution, previousLegacyInference: $0.speakerAttributionInference, previousUserSpeakerAssigned: $0.isUserSpeakerAssigned) }
            try session.mergeSpeakers(source, into: targetID)
            return .merge(sourceID: source, targetID: targetID, movedSegments: movedSegments)
        }
    }

    /// `expectedCorrection` protects an undo offered for one correction from taking back a later one.
    @discardableResult
    func undoTranscriptCorrection(sessionID: MeetingSessionID, expectedCorrection: UUID? = nil,
                                  expectedOwnership: MeetingProfileOwnership? = nil) async throws -> MeetingSession {
        guard !self.isMutatingSession else { throw MeetingCoordinatorError.activityInProgress }
        self.isMutatingSession = true
        defer { self.releaseMutationGate() }

        await self.ensureRestored()
        await self.flushQueuedPersistence()

        guard var stack = self.correctionUndoStacks[sessionID], let entry = stack.last,
              expectedCorrection == nil || entry.id == expectedCorrection else {
            throw MeetingCoordinatorError.noCorrectionToUndo
        }

        var target = try await self.resolveSession(sessionID)

        try self.assertSafeToCorrect(sessionID: sessionID)
        try Task.checkCancellation()
        try Self.validateCorrectionOwnership(target, expected: expectedOwnership)
        guard Self.correctionOwnership(target) == entry.ownership else { throw AccountError.staleOperation }
        let correction = entry.correction
        stack.removeLast()

        guard Self.applyInverse(correction, to: &target) else {
            // Inverse target no longer exists: drop the stale entry, never save a no-op.
            self.correctionUndoStacks[sessionID] = stack
            throw MeetingCoordinatorError.noCorrectionToUndo
        }
        // Deliberate: undo bumps updatedAt like any other mutation rather than restoring the prior value.
        target.updatedAt = Date()

        do {
            if target.piiRedactionEnabled == true, correction.requiresTranscriptPrivacyPublication {
                target = try await self.redactedTranscriptCorrection(target, rows: correction.correctedWordRows)
            }
            try Task.checkCancellation()
            try self.assertSafeToCorrect(sessionID: sessionID)
            guard Self.correctionOwnership(target) == entry.ownership else { throw AccountError.staleOperation }
            try await self.store.save(target)
        } catch {
            stack.append(entry)
            self.correctionUndoStacks[sessionID] = stack
            throw error
        }
        self.correctionUndoStacks[sessionID] = stack

        self.refreshSlots(with: target)
        self.send(.edit(sessionID))
        return target
    }

    /// Pichi: what the next undo changes, for the page that shows it while it is being stored.
    func correctionUndo(sessionID: MeetingSessionID) -> (inout MeetingSession) -> Void {
        let correction = self.correctionUndoStacks[sessionID]?.last?.correction
        return { session in if let correction { _ = Self.applyInverse(correction, to: &session) } }
    }

    func canUndoCorrection(sessionID: MeetingSessionID) -> Bool {
        !(self.correctionUndoStacks[sessionID]?.isEmpty ?? true)
    }

    /// The correction the next undo takes back.
    func latestCorrectionID(sessionID: MeetingSessionID) -> UUID? {
        self.correctionUndoStacks[sessionID]?.last?.id
    }

    /// Not a transcript correction: does not push onto `correctionUndoStacks`.
    /// `replacing` names the title this change expects; a different title, renamed in the meantime, is kept.
    @discardableResult
    func renameSession(sessionID: MeetingSessionID, to title: String, replacing expected: String? = nil,
                       expectedOwnership: MeetingProfileOwnership? = nil) async throws -> MeetingSession {
        if self.isPipelineSession(sessionID) {
            return try await self.renamePipelineSession(sessionID: sessionID, to: title, replacing: expected, expectedOwnership: expectedOwnership)
        }
        if self.activeSession?.id == sessionID, self.isRecording {
            return try await self.renameRecordingSession(sessionID: sessionID, to: title, expectedOwnership: expectedOwnership)
        }
        return try await self.renameSavedSession(sessionID: sessionID, to: title, replacing: expected,
                                                 expectedOwnership: expectedOwnership, releasingPipelineEdit: false)
    }

    /// `releasingPipelineEdit` writes a title the released pipeline left in memory: it saves even
    /// when memory already shows it, and only a new capture or processing of the meeting refuses.
    private func renameSavedSession(sessionID: MeetingSessionID, to title: String, replacing expected: String? = nil,
                                    expectedOwnership: MeetingProfileOwnership?, releasingPipelineEdit: Bool) async throws -> MeetingSession {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await self.changeSavedTitle(sessionID: sessionID, expectedOwnership: expectedOwnership,
                                               releasingPipelineEdit: releasingPipelineEdit) { session in
            if let expected, session.title != expected { return false }
            guard !trimmed.isEmpty else { throw MeetingDomainError.emptyMeetingTitle }
            // Submitting the name as shown keeps a default title default, so calendar naming still applies.
            guard releasingPipelineEdit || session.displayTitle != trimmed || session.automaticTitle != nil else { return false }
            session.title = trimmed
            session.defaultTitleBase = nil
            session.automaticTitle = nil
            session.generatedTitle = nil
            return true
        }
    }

    /// The one path that retitles a saved meeting: a rename, or a title generated from the transcript.
    private func changeSavedTitle(
        sessionID: MeetingSessionID,
        expectedOwnership: MeetingProfileOwnership? = nil,
        releasingPipelineEdit: Bool = false,
        _ change: (inout MeetingSession) throws -> Bool
    ) async throws -> MeetingSession {
        guard !self.isMutatingSession else { throw MeetingCoordinatorError.activityInProgress }
        self.isMutatingSession = true
        defer { self.releaseMutationGate() }

        await self.ensureRestored()
        await self.flushQueuedPersistence()

        let current = try await self.resolveSession(sessionID)

        if releasingPipelineEdit {
            guard !self.isHeldByCaptureOrProcessing(sessionID) else { throw MeetingCoordinatorError.activityInProgress }
        } else {
            try self.assertSafeToMutate(sessionID: sessionID)
        }
        try Self.validateCorrectionOwnership(current, expected: expectedOwnership)

        var target = current
        guard try change(&target) else { return current }

        let directory: URL?
        if let directoryOwner = expectedOwnership ?? target.profileOwnership {
            directory = try await self.store.existingSessionDirectory(for: sessionID, expectedOwnership: directoryOwner)
        } else {
            // Legacy ownerless guest mode has one root and no account fallback. Custom
            // ownerless stores retain their existing summary-migration compatibility.
            directory = try await self.store.existingSessionDirectory(for: sessionID)
        }
        if let directory {
            try await Task.detached(priority: .utility) {
                try MeetingSavedSummary.migrateLegacySummaries(in: directory, for: current)
                #if os(macOS)
                    try PichiMeetingSummaryArtifact.migrateTitledFingerprint(in: directory, for: current)
                #endif
            }.value
        }

        target.updatedAt = Date()
        try await self.store.save(target)
        if self.refusedPipelineTitleID == sessionID { self.refusedPipelineTitleID = nil }

        self.refreshSlots(with: target)
        self.send(.edit(sessionID))
        return target
    }

    // MARK: - Generated titles

    /// Names finished meetings that still have their automatic name, newest first and one at a time,
    /// such as those recorded before titles came from the transcript. Waits out any recording,
    /// and stops for this launch when the model is unavailable. The app leaves out the meetings the
    /// model cannot read, so a history in another language is not tried again on every launch.
    func nameSavedMeetings(where canName: @escaping @Sendable (MeetingSession) -> Bool = { _ in true }) {
        guard self.savedMeetingNaming == nil else { return }
        self.savedMeetingNaming = Task(priority: .utility) { @MainActor [weak self] in
            guard let self else { return }
            let sessionIDs: [MeetingSessionID]
            do {
                sessionIDs = try await self.store.loadHistoryList()
                    .filter { $0.state == .completed && $0.canTakeGeneratedTitle && canName($0) }
                    .map(\.id)
            } catch {
                DebugLogger.shared.log("Saved meetings were not named: history did not load", level: .warning, source: "MeetingTitle")
                return
            }
            for sessionID in sessionIDs {
                await self.waitForNoMeetingInProgress()
                guard !Task.isCancelled else { return }
                guard self.titleTasks[sessionID] == nil, !self.titlesBeingGenerated.contains(sessionID),
                      let session = try? await self.store.loadTranscript(id: sessionID),
                      let naming = self.generateTitleIfNeeded(for: session)
                else { continue }
                if await naming.value == .unavailable { return }
            }
        }
    }

    private func waitForNoMeetingInProgress() async {
        for await state in self.$state.values where !state.isInProgress {
            return
        }
    }

    /// Names a finished meeting from its transcript because the user asked, whatever its name is now.
    /// Saved like a rename, so a calendar event found later does not replace it.
    func autoGenerateTitle(sessionID: MeetingSessionID, expectedOwnership: MeetingProfileOwnership? = nil) async throws -> MeetingSession {
        guard !self.titlesBeingGenerated.contains(sessionID) else { throw MeetingCoordinatorError.activityInProgress }
        self.titlesBeingGenerated.insert(sessionID)
        defer { self.titlesBeingGenerated.remove(sessionID) }
        await self.ensureRestored()
        let session = try await self.resolveSession(sessionID)
        try Self.validateCorrectionOwnership(session, expected: expectedOwnership)
        guard session.state == .completed, !session.isLocalContentConcealed else { throw MeetingTitleRequestError.failed }
        // The user's request replaces an automatic run for the same meeting.
        self.titleTasks[sessionID]?.task.cancel()
        self.titleTasks[sessionID] = nil
        let outcome = await MeetingTitleGeneration.title(for: session, generate: self.titleGenerator, timeout: self.titleTimeout)
        switch outcome {
        case let .titled(title):
            // A name typed while the model worked is newer than this one, so it stays.
            return try await self.renameSession(sessionID: sessionID, to: title, replacing: session.title,
                                                expectedOwnership: expectedOwnership)
        case .tooShort:
            throw MeetingTitleRequestError.tooShort
        case .unavailable:
            throw MeetingTitleRequestError.unavailable
        case let .failed(reason):
            DebugLogger.shared.log("Meeting \(sessionID): no title made on request (\(reason))", source: "MeetingTitle")
            throw MeetingTitleRequestError.failed
        }
    }

    /// Starts after the transcript is saved and never delays it. Any failure keeps the automatic name.
    @discardableResult
    private func generateTitleIfNeeded(for session: MeetingSession) -> Task<MeetingTitleGeneration.Outcome?, Never>? {
        guard session.state == .completed, session.canTakeGeneratedTitle else { return nil }
        let sessionID = session.id
        let runID = UUID()
        let generate = self.titleGenerator
        let timeout = self.titleTimeout
        self.titleTasks[sessionID]?.task.cancel()
        let task = Task(priority: .utility) { @MainActor [weak self] () -> MeetingTitleGeneration.Outcome? in
            let outcome = await MeetingTitleGeneration.title(for: session, generate: generate, timeout: timeout)
            guard let self, !Task.isCancelled, self.titleTasks[sessionID]?.id == runID else { return nil }
            defer { if self.titleTasks[sessionID]?.id == runID { self.titleTasks[sessionID] = nil } }
            switch outcome {
            case .tooShort:
                DebugLogger.shared.log("Meeting \(sessionID): kept automatic title (transcript too short)", source: "MeetingTitle")
            case let .failed(reason):
                DebugLogger.shared.log("Meeting \(sessionID): kept automatic title (\(reason))", source: "MeetingTitle")
            case .unavailable:
                DebugLogger.shared.log("Meeting \(sessionID): kept automatic title (model unavailable)", source: "MeetingTitle")
            case let .titled(title):
                await self.saveGeneratedTitle(title, sessionID: sessionID, runID: runID, expectedOwnership: session.profileOwnership)
            }
            return outcome
        }
        self.titleTasks[sessionID] = (runID, task)
        return task
    }

    private func saveGeneratedTitle(_ title: String, sessionID: MeetingSessionID, runID: UUID,
                                    expectedOwnership: MeetingProfileOwnership?) async {
        // The transcript was saved moments ago, so the stop, an audio sweep or an edit may still hold the session.
        for _ in 0..<50 {
            guard self.titleTasks[sessionID]?.id == runID, !Task.isCancelled else { return }
            if !self.isMutatingSession, !self.hasBlockingActivityTask, !self.isDeleting { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard self.titleTasks[sessionID]?.id == runID, !Task.isCancelled else { return }
        do {
            let saved = try await self.changeSavedTitle(sessionID: sessionID, expectedOwnership: expectedOwnership) { session in
                guard session.state == .completed else { return false }
                return session.applyGeneratedTitle(title)
            }
            guard saved.generatedTitle?.title == title, saved.title == title else {
                DebugLogger.shared.log("Meeting \(sessionID): kept the title it was given while naming", source: "MeetingTitle")
                return
            }
            DebugLogger.shared.log("Meeting \(sessionID): named from its transcript", source: "MeetingTitle")
            self.generatedTitleSaved.send(saved)
        } catch {
            DebugLogger.shared.log(
                "Meeting \(sessionID): kept automatic title errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))",
                level: .warning,
                source: "MeetingTitle"
            )
        }
    }

    /// Another profile must not receive a title made from this one's transcripts.
    private func cancelTitleGeneration() async {
        let naming = self.savedMeetingNaming
        let runs = self.titleTasks.values.map(\.task)
        self.savedMeetingNaming = nil
        self.titleTasks.removeAll()
        naming?.cancel()
        runs.forEach { $0.cancel() }
        await naming?.value
        for run in runs { _ = await run.value }
    }

    // MARK: - Audio retention

    /// Manifest-first: cleared manifest saved before file removal, so a crash between the two
    /// leaves a leftover `tracks/` that the sweep heals. Undo stack survives (audio-independent).
    @discardableResult
    func deleteAudio(sessionID: MeetingSessionID, expectedOwnership: MeetingProfileOwnership? = nil) async throws -> MeetingSession {
        guard !self.isMutatingSession else { throw MeetingCoordinatorError.activityInProgress }
        self.isMutatingSession = true
        defer { self.releaseMutationGate() }

        await self.ensureRestored()
        await self.flushQueuedPersistence()
        await self.audioCompaction?.remove(sessionID)

        var target = try await self.resolveSession(sessionID)

        try self.assertSafeToMutate(sessionID: sessionID)
        try Self.validateCorrectionOwnership(target, expected: expectedOwnership)
        if target.piiRedactionEnabled == true, self.isPrivacyModelHeldBack {
            throw MeetingCoordinatorError.activityInProgress
        }

        target = try await self.applyAudioDeletion(to: target, expectedOwnership: expectedOwnership)

        self.refreshSlots(with: target)
        return target
    }

    /// Both paths hold the mutation gate. Manual deletion is explicit; only automatic
    /// deletion must still be authorized by the current retention policy at handoff.
    private func applyAudioDeletion(
        to inputTarget: MeetingSession,
        expectedOwnership: MeetingProfileOwnership? = nil,
        sweepProfile: PrivateProfileSnapshot? = nil
    ) async throws -> MeetingSession {
        var target = inputTarget
        // A standalone movie has no separate audio to erase. Only deleting the whole meeting removes its sound.
        guard target.isScreenRecording != true else { throw CocoaError(.featureUnsupported) }
        guard target.retention.audioDeletedAt == nil else { return target }
        if sweepProfile != nil, self.refusedPipelineTitleID == target.id,
           let shown = self.latestCompletedSession, shown.id == target.id, shown.state == .completed,
           target.state == .completed, shown.processingAttempts.last?.id == target.processingAttempts.last?.id,
           Self.correctionOwnership(shown) == Self.correctionOwnership(target), shown.updatedAt >= target.updatedAt,
           shown.defaultTitleBase == nil, shown.automaticTitle == nil, shown.generatedTitle == nil {
            target.title = shown.title
            target.defaultTitleBase = nil
            target.automaticTitle = nil
            target.generatedTitle = nil
        }
        for index in target.audioTracks.indices {
            target.audioTracks[index].chunks = []
        }
        target.retention.audioDeletedAt = Date()
        target.updatedAt = Date()
        if target.piiRedactionEnabled == true {
            guard let redactor = try self.redactorProvider() else { throw MeetingPrivacyPublicationError.redactorUnavailable }
            target = try await MeetingTranscriptPrivacyPolicy.redactedCopy(session: target, using: redactor, preservingPublicationArtifacts: true)
        }
        if let sweepProfile {
            // Compaction and privacy work can suspend without blocking a change to Settings.
            // Read the persisted version without opening audio. Even edits that leave the
            // timestamp alone (location or compact audio) must survive an older sweep.
            guard let current = try await self.store.loadTranscript(id: inputTarget.id),
                  current == inputTarget else {
                throw SweepDeferred(until: Date().addingTimeInterval(60))
            }
            try self.requireExpiredAudio(current, owner: expectedOwnership, profile: sweepProfile)
        }
        try await self.store.save(target)
        if sweepProfile == nil { self.audioDeletionSaved.send(target) }
        if self.refusedPipelineTitleID == target.id { self.refusedPipelineTitleID = nil }
        do {
            if let owner = expectedOwnership ?? target.profileOwnership {
                try await self.store.deleteAudioFiles(for: target.id, expectedOwnership: owner)
            } else {
                try await self.store.deleteAudioFiles(for: target.id)
            }
        } catch {
            DebugLogger.shared.warning(
                "Failed to remove audio files for \(target.id) after save; sweep will heal it later: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))",
                source: "MeetingSessionCoordinator"
            )
        }
        return target
    }

    private struct SweepDeferred: Error {
        let until: Date?
    }

    /// No suspension between the last check and handing the cleared manifest to the store.
    private func requireExpiredAudio(
        _ session: MeetingSession, owner: MeetingProfileOwnership?, profile: PrivateProfileSnapshot
    ) throws {
        guard !Task.isCancelled, self.terminationTask == nil,
              PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(profile),
              (owner ?? .guest).matchesPersistedOwner(session.profileOwnership) else { throw SweepDeferred(until: nil) }
        let policy = self.settings.meetingAudioRetentionPolicy
        guard session.retention.audioDeletedAt == nil, Self.isSweepEligible(session, policy: policy),
              let deadline = policy.deadline(endedAt: session.endedAt, startedAt: session.startedAt)
        else { throw SweepDeferred(until: nil) }
        guard deadline <= Date() else { throw SweepDeferred(until: deadline) }
        guard self.isSafeToSweep(sessionID: session.id), !self.defersSweepForRecording else {
            throw SweepDeferred(until: Date().addingTimeInterval(60))
        }
    }

    private func releaseMutationGate() {
        self.isMutatingSession = false
        let waiters = self.mutationGateWaiters
        self.mutationGateWaiters.removeAll()
        waiters.forEach { $0.resume() }
        // A sweep re-armed during termination would race the app's exit.
        guard self.sweepPending else { return }
        self.sweepPending = false
        guard self.terminationTask == nil else { return }
        Task { @MainActor [weak self] in await self?.sweepExpiredAudio() }
    }

    /// Pichi: on iPhone and iPad the cleanup reads every recording through the same store a start
    /// and a recording write to, so it waits until both are over.
    private var defersSweepForRecording: Bool {
        #if os(iOS)
        if self.requestedStarts > 0 { return true }
        switch self.state {
        case .preparing, .recording, .recordingDegraded, .stopping: return true
        case .idle, .processing, .completed, .interrupted, .failed: return false
        }
        #else
        return false
        #endif
    }

    private func runSkippedSweep() async {
        guard self.sweepSkippedForStart, !self.defersSweepForRecording else { return }
        await self.sweepExpiredAudio()
    }

    /// Skips (pending) while another sweep or mutation is in flight; the releasing op reschedules it.
    /// Manifests are decoded before the mutation gate that Start and the other mutations check, so a
    /// long history does not hold them. The gate covers only revalidation, healing and deletion.
    func sweepExpiredAudio() async {
        guard !self.defersSweepForRecording else {
            self.sweepSkippedForStart = true
            return
        }
        self.sweepSkippedForStart = false
        guard !self.isMutatingSession, !self.isReadingRetentionSessions else {
            self.sweepPending = true
            return
        }
        let sweepProfile = PrivateProfileStorage.current
        self.isReadingRetentionSessions = true
        // Every way out of the sweep must let go of a profile change that waits for it.
        defer {
            let waiters = self.retentionReadWaiters
            self.retentionReadWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        // A queued tail save landing after this read would hide a newly eligible session.
        await self.flushQueuedPersistence()

        let sessions: [MeetingSession]
        do {
            sessions = try await self.store.loadHistoryForMaintenance()
            self.addressBackfill?.consider(sessions)
            // Sound that this policy deletes in a moment is not worth compressing.
            self.audioCompaction?.consider(sessions, keepsSound: self.settings.meetingAudioRetentionPolicy != .afterTranscription)
        } catch {
            self.finishRetentionRead()
            DebugLogger.shared.warning(
                "Retention sweep could not load sessions; leaving the current timer as-is: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))",
                source: "MeetingSessionCoordinator"
            )
            return
        }
        // A start asked for while the history was read goes first.
        guard !self.defersSweepForRecording else {
            self.sweepSkippedForStart = true
            self.finishRetentionRead()
            return
        }
        let maintenanceOwners = Dictionary(sessions.compactMap { session in
            session.profileOwnership.map { (session.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        var leftovers: [(id: MeetingSessionID, ownership: MeetingProfileOwnership?, leftover: LeftoverAudio)] = []
        for session in sessions {
            if let leftover = await self.leftoverAudio(for: session) {
                leftovers.append((session.id, session.profileOwnership, leftover))
            }
        }
        self.isReadingRetentionSessions = false
        let policy = self.settings.meetingAudioRetentionPolicy
        let now = Date()
        var nextDeadline: Date?
        var expiredIDs: [MeetingSessionID] = []
        for session in sessions where session.retention.audioDeletedAt == nil && Self.isSweepEligible(session, policy: policy) {
            guard let deadline = policy.deadline(endedAt: session.endedAt, startedAt: session.startedAt) else { continue }
            if deadline.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate {
                expiredIDs.append(session.id)
            } else if nextDeadline.map({ deadline < $0 }) ?? true {
                nextDeadline = deadline
            }
        }
        guard !leftovers.isEmpty || !expiredIDs.isEmpty else {
            self.scheduleRetentionTimer(nextDeadline: nextDeadline)
            self.finishRetentionRead()
            return
        }
        guard self.terminationTask == nil else { return }
        guard !self.isMutatingSession else {
            self.sweepPending = true
            return
        }
        guard self.startReservation == nil else {
            // Recording admission takes precedence over maintenance; a short re-arm finishes it.
            self.sweepPending = false
            self.scheduleRetentionTimer(nextDeadline: min(nextDeadline ?? .distantFuture, now.addingTimeInterval(60)))
            return
        }
        self.isMutatingSession = true
        defer { self.releaseMutationGate() }

        // A queued tail save landing after our deletes would resurrect the audio manifest.
        await self.flushQueuedPersistence()

        // A quit waits for the gate. What is left is swept at the next launch.
        for (id, ownership, leftover) in leftovers where self.terminationTask == nil && self.isSafeToSweep(sessionID: id) {
            switch leftover {
            case let .workingState(directory): try? MeetingRetainedProcessingCheckpoint.remove(in: directory)
            case .audioFiles:
                if let ownership { try? await self.store.deleteAudioFiles(for: id, expectedOwnership: ownership) }
                else { try? await self.store.deleteAudioFiles(for: id) }
            }
        }

        var deletedAudio = false
        for id in expiredIDs where self.terminationTask == nil {
            guard !Task.isCancelled, PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(sweepProfile) else { break }
            guard self.isSafeToSweep(sessionID: id) else {
                // Contended, not expired: retry soon.
                nextDeadline = min(nextDeadline ?? .distantFuture, Date().addingTimeInterval(60))
                continue
            }
            do {
                // A cached visible slot can predate a manifest edit. Begin and end this
                // operation against the same source, retaining the catalog's owner pin.
                guard let session = try await self.store.loadTranscript(id: id), session.id == id else { continue }
                let owner = maintenanceOwners[id]
                try self.requireExpiredAudio(session, owner: owner, profile: sweepProfile)
                await self.audioCompaction?.remove(id)
                let target = try await self.applyAudioDeletion(to: session, expectedOwnership: owner, sweepProfile: sweepProfile)
                self.refreshSlots(with: target)
                deletedAudio = true
            } catch let deferred as SweepDeferred {
                if let date = deferred.until { nextDeadline = min(nextDeadline ?? .distantFuture, date) }
            } catch {
                DebugLogger.shared.warning(
                    "Retention sweep failed for \(id): errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))",
                    source: "MeetingSessionCoordinator"
                )
            }
        }

        if deletedAudio { self.retentionSweepRevision &+= 1 }
        self.scheduleRetentionTimer(nextDeadline: nextDeadline)
    }

    /// A request that arrived while manifests were being read runs once this read is finished.
    private func finishRetentionRead() {
        self.isReadingRetentionSessions = false
        guard self.sweepPending, !self.isMutatingSession else { return }
        self.sweepPending = false
        guard self.terminationTask == nil else { return }
        Task { @MainActor [weak self] in await self?.sweepExpiredAudio() }
    }

    private enum LeftoverAudio {
        case workingState(URL)
        case audioFiles
    }

    /// Read-only. An empty recreated tracks directory alone is not crash residue. Working-state
    /// files can outlive tracks after interruption and must also trigger the existing cleanup.
    private func leftoverAudio(for session: MeetingSession) async -> LeftoverAudio? {
        guard session.isScreenRecording != true else { return nil }
        let fullyCompleted = session.state == .completed && session.transcriptIsComplete == true
        guard session.retention.audioDeletedAt != nil || fullyCompleted else { return nil }
        let directory: URL?
        if let owner = session.profileOwnership {
            directory = try? await self.store.existingSessionDirectory(for: session.id, expectedOwnership: owner)
        } else { directory = try? await self.store.existingSessionDirectory(for: session.id) }
        guard let directory else { return nil }
        let hasWorkingState = (try? MeetingRetainedProcessingCheckpoint.hasWorkingState(in: directory)) ?? false
        if session.retention.audioDeletedAt == nil {
            // Completion is already durable. A crash before cache removal must not retain
            // sensitive working text indefinitely under a never-delete-audio policy.
            return hasWorkingState ? .workingState(directory) : nil
        }
        let tracksPath = directory.appendingPathComponent("tracks", isDirectory: true).path
        let hasAudio = (try? FileManager.default.contentsOfDirectory(atPath: tracksPath).isEmpty == false) ?? false
        let hasLegacyCheckpoint = FileManager.default.fileExists(atPath: directory.appendingPathComponent("checkpoint.json").path)
        return hasAudio || hasWorkingState || hasLegacyCheckpoint ? .audioFiles : nil
    }

    /// A quiescent active slot (resolved offer, parked completed session) is safe to sweep.
    /// A queued meeting or an admitted retry still needs its audio, even before it has an active slot.
    private func isSafeToSweep(sessionID: MeetingSessionID) -> Bool {
        guard !self.isPipelineSession(sessionID), !self.waitingProcessing.contains(sessionID) else { return false }
        guard self.activeSession?.id == sessionID else { return true }
        return !self.hasBlockingActivityTask && !self.isProcessing && !self.isRecording && !self.isDeleting
    }

    static func isSweepEligible(_ session: MeetingSession, policy: MeetingAudioRetentionPolicy) -> Bool {
        guard session.isScreenRecording != true else { return false }
        switch session.state {
        case .completed:
            // Delete-after-transcription must not cost the audio of a transcript that is known to be
            // incomplete: the saved audio is the only way to retry the missing interval. Dated
            // policies still expire it at their deadline.
            if policy == .afterTranscription, session.hasIncompleteTranscriptCoverage { return false }
            return true
        case .failed, .interrupted:
            // Dismissed wrecks don't keep audio forever; unresolved ones are never swept.
            return session.recoveryResolvedAt != nil
        default:
            return false
        }
    }

    /// Exposed for tests only: whether a future-deadline sweep is currently scheduled.
    var hasScheduledRetentionSweep: Bool {
        self.retentionTimerTask != nil
    }

    private func scheduleRetentionTimer(nextDeadline: Date?) {
        self.retentionTimerTask?.cancel()
        guard let nextDeadline else {
            self.retentionTimerTask = nil
            return
        }
        // Daily bound: protects the UInt64 conversion and self-heals miscomputed deadlines.
        let delaySeconds = min(max(0, nextDeadline.timeIntervalSinceNow), 86_400)
        self.retentionTimerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.sweepExpiredAudio()
        }
    }

    /// False when the inverse's target no longer exists; caller must not save or re-push.
    private static func applyInverse(_ correction: TranscriptCorrection, to session: inout MeetingSession) -> Bool {
        switch correction {
        case let .editText(segmentID, previousText, previousOriginalText, previousHeardText, previousUserTextEdited, previousPrivacyReplacement, previousRevision):
            guard let index = session.transcriptSegments.firstIndex(where: { $0.id == segmentID }) else { return false }
            session.transcriptSegments[index].$text = previousText
            session.transcriptSegments[index].originalText = previousOriginalText
            session.transcriptSegments[index].heardText = previousHeardText
            session.transcriptSegments[index].isUserTextEdited = previousUserTextEdited
            session.transcriptSegments[index].containsPrivacyReplacement = previousPrivacyReplacement
            session.transcriptSegments[index].revision = previousRevision
            return true
        case let .words(rows):
            let indices = Dictionary(uniqueKeysWithValues: session.transcriptSegments.enumerated().map { ($0.element.id, $0.offset) })
            guard !rows.isEmpty, rows.allSatisfy({ indices[$0.segmentID] != nil }) else { return false }
            for row in rows {
                guard let index = indices[row.segmentID] else { return false }
                session.transcriptSegments[index].$text = row.previousText
                session.transcriptSegments[index].heardText = row.previousHeardText
                session.transcriptSegments[index].containsPrivacyReplacement = row.previousPrivacyReplacement
            }
            return true
        case let .rename(speakerID, previousName, previousGeneratedNumber, previousCustomDisplayName):
            guard let index = session.speakers.firstIndex(where: { $0.id == speakerID }) else { return false }
            session.speakers[index].displayName = previousName
            session.speakers[index].generatedParticipantNumber = previousGeneratedNumber
            session.speakers[index].usesCustomDisplayName = previousCustomDisplayName
            return true
        case let .localUserRole(entries):
            let indices = Dictionary(uniqueKeysWithValues: session.speakers.enumerated().map { ($0.element.id, $0.offset) })
            guard !entries.isEmpty, entries.allSatisfy({ indices[$0.speakerID] != nil }) else { return false }
            for entry in entries {
                guard let index = indices[entry.speakerID] else { return false }
                session.speakers[index].isLocalUser = entry.previousIsLocalUser
                session.speakers[index].displayName = entry.previousName
                session.speakers[index].generatedParticipantNumber = entry.previousGeneratedNumber
                session.speakers[index].usesCustomDisplayName = entry.previousCustomDisplayName
                session.speakers[index].identityIsProvisional = entry.previousIdentityIsProvisional
            }
            return true
        case let .reassign(entries):
            let indices = Dictionary(uniqueKeysWithValues: session.transcriptSegments.enumerated().map { ($0.element.id, $0.offset) })
            guard !entries.isEmpty, entries.allSatisfy({ indices[$0.segmentID] != nil }) else { return false }
            for entry in entries {
                guard let index = indices[entry.segmentID] else { return false }
                session.transcriptSegments[index].speakerID = entry.previousSpeakerID
                session.transcriptSegments[index].speakerAttribution = entry.previousSpeakerAttribution
                session.transcriptSegments[index].speakerAttributionInference = entry.previousLegacyInference
                session.transcriptSegments[index].overlap = entry.previousOverlap
                session.transcriptSegments[index].attributionState = entry.previousAttributionState
                session.transcriptSegments[index].isUserSpeakerAssigned = entry.previousUserSpeakerAssigned
                session.transcriptSegments[index].revision = entry.previousRevision
            }
            return true
        case let .nameUnknown(
            segmentID,
            createdSpeakerID,
            previousOverlap,
            previousAttributionState,
            previousSpeakerAttribution,
            previousLegacyInference,
            previousUserSpeakerAssigned,
            previousRevision
        ):
            guard let segmentIndex = session.transcriptSegments.firstIndex(where: { $0.id == segmentID }),
                  session.transcriptSegments[segmentIndex].speakerID == createdSpeakerID,
                  let speakerIndex = session.speakers.firstIndex(where: { $0.id == createdSpeakerID })
            else { return false }
            session.speakers.remove(at: speakerIndex)
            session.transcriptSegments[segmentIndex].speakerID = nil
            session.transcriptSegments[segmentIndex].speakerAttribution = previousSpeakerAttribution
            session.transcriptSegments[segmentIndex].speakerAttributionInference = previousLegacyInference
            session.transcriptSegments[segmentIndex].isUserSpeakerAssigned = previousUserSpeakerAssigned
            session.transcriptSegments[segmentIndex].overlap = previousOverlap
            session.transcriptSegments[segmentIndex].attributionState = previousAttributionState
            session.transcriptSegments[segmentIndex].revision = previousRevision
            return true
        case let .merge(sourceID, _, movedSegments):
            guard let index = session.speakers.firstIndex(where: { $0.id == sourceID }) else { return false }
            session.speakers[index].mergedIntoSpeakerID = nil
            let previousByID = Dictionary(uniqueKeysWithValues: movedSegments.map { ($0.id, $0) })
            for segmentIndex in session.transcriptSegments.indices {
                guard let previous = previousByID[session.transcriptSegments[segmentIndex].id] else { continue }
                session.transcriptSegments[segmentIndex].speakerID = sourceID
                session.transcriptSegments[segmentIndex].speakerAttribution = previous.previousSpeakerAttribution
                session.transcriptSegments[segmentIndex].speakerAttributionInference = previous.previousLegacyInference
                session.transcriptSegments[segmentIndex].isUserSpeakerAssigned = previous.previousUserSpeakerAssigned
                session.transcriptSegments[segmentIndex].revision = previous.previousRevision
            }
            return true
        case let .renameBatch(entries):
            var restored = false
            for entry in entries {
                guard let index = session.speakers.firstIndex(where: { $0.id == entry.speakerID }) else { continue }
                session.speakers[index].displayName = entry.previousName
                session.speakers[index].generatedParticipantNumber = entry.previousGeneratedNumber
                session.speakers[index].usesCustomDisplayName = entry.previousCustomDisplayName
                restored = true
            }
            return restored
        case let .speakerEdits(previousSpeakers, assignments):
            guard Set(session.speakers.map(\.id)) == Set(previousSpeakers.map(\.id)) else { return false }
            if !assignments.isEmpty, !Self.applyInverse(.reassign(assignments), to: &session) { return false }
            session.speakers = previousSpeakers
            return true
        case let .editTexts(previous):
            let indices = Dictionary(uniqueKeysWithValues: session.transcriptSegments.enumerated().map { ($0.element.id, $0.offset) })
            guard !previous.isEmpty, previous.allSatisfy({ indices[$0.id] != nil }) else { return false }
            for segment in previous { if let index = indices[segment.id] { session.transcriptSegments[index] = segment } }
            return true
        case let .nameUnknowns(previous, createdSpeakerID):
            guard Self.applyInverse(.editTexts(previous: previous), to: &session) else { return false }
            session.speakers.removeAll { $0.id == createdSpeakerID }
            return true
        }
    }

    /// Pichi: a transcription that failed behind another page was never shown, so nothing the person does
    /// next may count as dismissing it: a dismissed meeting's audio is deleted by retention. The meeting
    /// leaves the active slot unresolved and keeps its audio and Retry in history.
    func setAsideUnseenFailure(_ sessionID: MeetingSessionID) {
        guard let session = self.activeSession, session.id == sessionID,
              session.state == .interrupted || session.state == .failed,
              !self.isRecording, !self.isProcessing, !self.hasBlockingActivityTask, !self.isDeleting, !self.isMutatingSession
        else { return }
        self.enqueuePersistence(session)
        self.activeSession = nil
        self.trackHealth = [:]
        self.state = .idle
        self.continueWaitingProcessing()
    }

    func resetForNewMeeting() throws {
        guard !self.isRecording,
              !self.isProcessing,
              !self.hasBlockingActivityTask,
              !self.isDeleting
        else {
            throw MeetingCoordinatorError.activityInProgress
        }
        guard !self.isMutatingSession else {
            throw MeetingCoordinatorError.maintenanceInProgress
        }
        if var session = self.activeSession,
           session.state == .interrupted || session.state == .failed
        {
            if !self.waitingProcessing.contains(session.id) { session.recoveryResolvedAt = Date() }
            session.updatedAt = Date()
            self.enqueuePersistence(session)
            Task { @MainActor [weak self] in await self?.sweepExpiredAudio() }
        }
        self.activeSession = nil
        self.trackHealth = [:]
        self.state = .idle
        self.continueWaitingProcessing()
    }

    func ensureRestored() async {
        if let restoreTask {
            await restoreTask.value
            return
        }
        guard !self.retiringRecovery, self.terminationTask == nil, self.activeSession == nil else { return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            // Keep this task joinable through the final write, even if an earlier save failed.
            defer {
                if !self.retainedResultRetries.isEmpty { self.restoreTask = nil }
            }
            if self.retainedResultRetries.isEmpty {
                await self.restoreRecoverableSessionIfNeeded()
            } else {
                await self.retryRetainedResults()
            }
        }
        self.restoreTask = task
        await task.value
    }

    /// Clears only in-memory private projections. Stored recovery offers remain unchanged in
    /// their original profile; changing accounts must not dismiss or delete an unfinished meeting.
    func prepareForPrivateProfileTransition() async throws {
        guard self.isQuiescent, !self.retiringRecovery else { throw MeetingCoordinatorError.activityInProgress }
        self.retiringRecovery = true
        defer { self.retiringRecovery = false }
        // Waiting meetings belong to the profile being left; they keep their Retry in its history.
        self.waitingProcessing = MeetingWaitingProcessing()
        self.resumedProcessing = nil
        let resume = self.resumeTask
        resume?.cancel(); await resume?.value
        let timer = self.retentionTimerTask
        timer?.cancel(); await timer?.value; self.retentionTimerTask = nil; self.sweepPending = false
        if self.isReadingRetentionSessions {
            await withCheckedContinuation { self.retentionReadWaiters.append($0) }
        }
        self.locationTask?.cancel(); await self.locationTask?.value; self.locationTask = nil
        await self.cancelTitleGeneration()
        // Pichi: the positions of the profile being left are not sent from the next one.
        self.addressBackfill?.forget()
        await self.audioCompaction?.forget()
        await self.restoreTask?.value
        await self.flushQueuedPersistence()
        guard self.isQuiescent else { throw MeetingCoordinatorError.activityInProgress }
        self.refusedPipelineTitleID = nil
        self.retainedResultRetries.removeAll()
        self.restoreTask = nil; self.activeSession = nil; self.latestCompletedSession = nil
        self.trackHealth = [:]; self.liveTranscript = .empty; self.pendingSpeech = .empty
        self.correctionUndoStacks.removeAll(); self.lastLiveSpeechAt = nil; self.captureStopHandoff = nil
        self.state = .idle
    }

    /// A full scan would re-offer unseen failures and let the next recording dismiss their audio.
    private func retryRetainedResults() async {
        let pending = self.retainedResultRetries
        self.retainedResultRetries.removeAll()
        for retry in pending {
            do { try await self.store.retryRetainedResult(retry) } catch {
                self.retainedResultRetries.append(retry)
                DebugLogger.shared.log("Meeting recovery save retry failed: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))")
            }
        }
    }

    private func restoreRecoverableSessionIfNeeded() async {
        let recoverable: [MeetingSession]
        do {
            recoverable = try await self.store.loadRecoverable()
        } catch {
            DebugLogger.shared.log("Meeting recovery scan failed; will retry next ensureRestored: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))")
            self.restoreTask = nil
            return
        }
        guard !recoverable.isEmpty else { return }

        var viable: [MeetingSession] = []
        for session in recoverable {
            if let restored = session.restoringCompletedResult() {
                do { try await self.store.save(restored) } catch {
                    self.retainedResultRetries.append(MeetingRetainedResultRetry(session))
                    DebugLogger.shared.log("Failed to persist retained meeting result for \(session.id): errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))")
                }
                if self.latestCompletedSession.map({ $0.startedAt < restored.startedAt }) ?? true {
                    self.latestCompletedSession = restored
                }
                continue
            }
            let expectedKinds: Set<MeetingAudioTrackKind> = session.mode.capturesComputerAudio
                ? [.applicationAudio, .microphone]
                : [.microphone]
            let hasExpectedTracks = Set(session.audioTracks.map(\.kind)) == expectedKinds
            if hasExpectedTracks, session.hasFinalizedAudio {
                viable.append(session)
                continue
            }
            // Non-viable sessions never occupy the active slot; a session already marked
            // .failed keeps its existing failure history instead of gaining a new one.
            if session.state == .failed {
                // Non-viable and already failed: nothing to offer now or later — resolve it
                // so it stops being rescanned. Audio stays on disk, reachable from history.
                if session.recoveryResolvedAt == nil {
                    var resolved = session
                    resolved.recoveryResolvedAt = Date()
                    resolved.updatedAt = Date()
                    await self.save(resolved, logging: "recovery_resolve")
                }
                continue
            }
            var failedSession = session
            failedSession.state = .failed
            if session.hasFinalizedAudio, failedSession.endedAt == nil {
                let backfilled = session.audioTracks
                    .compactMap(\.health.lastSampleAt)
                    .max() ?? session.updatedAt
                failedSession.endedAt = max(backfilled, session.startedAt)
            }
            let failure = Self.nonViableRecoveryFailure(for: session)
            if failedSession.failures.last?.code != failure.code {
                failedSession.failures.append(failure)
            }
            failedSession.updatedAt = Date()
            do { try await self.store.save(failedSession) } catch {
                DebugLogger.shared.log("Failed to persist non-viable recovery classification for \(session.id): errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))")
            }
        }
        self.processingLogger("Meeting recovery_scan recoverable=\(recoverable.count) viable=\(viable.count)")
        guard !viable.isEmpty else {
            if let completed = self.latestCompletedSession { self.send(.restoreResult(completed.id)) }
            return
        }

        guard let active = viable.sorted(by: { lhs, rhs in
            lhs.startedAt != rhs.startedAt
                ? lhs.startedAt < rhs.startedAt
                : lhs.id.uuidString < rhs.id.uuidString
        }).last else { return }

        for session in viable {
            guard session.id == active.id else {
                guard session.state != .interrupted, session.state != .failed else { continue }
                let updated = Self.markRecoverableInterrupted(session)
                do { try await self.store.save(updated) } catch {
                    DebugLogger.shared.log("Failed to persist deferred recovery for \(session.id): errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))")
                }
                continue
            }
            if session.state == .failed,
               let failure = session.failures.last,
               failure.recoverable
            {
                // Preserve today's behavior: a failed-but-recoverable session is re-offered as-is.
                self.activeSession = session
                self.trackHealth = Dictionary(uniqueKeysWithValues: session.audioTracks.map { ($0.kind, $0.health) })
                self.send(.fail(session.id, failure))
            } else {
                let updated = Self.markRecoverableInterrupted(session)
                await self.save(updated, logging: "recovery_offer")
                self.activeSession = updated
                self.trackHealth = Dictionary(uniqueKeysWithValues: updated.audioTracks.map { ($0.kind, $0.health) })
                self.send(.interrupt(updated.id))
            }
        }
    }

    func shutdownForTermination() async {
        if let terminationTask = self.terminationTask {
            await terminationTask.value
            return
        }
        // Pichi: read before the task exists, which itself counts as such work.
        let hasRecordingWork = self.ownsRecordingWork
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performShutdownForTermination(hasRecordingWork: hasRecordingWork)
        }
        self.terminationTask = task
        await task.value
    }

    private func performShutdownForTermination(hasRecordingWork: Bool) async {
        // Pichi: without a recording this is a quit step of 3 s, so queued edits are saved before anything that waits.
        // A recording is stopped first: a slow save must not keep the microphone open.
        let mutationDeadline = ContinuousClock.now + .seconds(hasRecordingWork ? 5 : 2)
        if !hasRecordingWork { await self.flushQueuedPersistence() }
        self.locationTask?.cancel()
        await self.locationTask?.value
        self.locationTask = nil
        // Invalidate a suspended permission/lease start before draining capture. Its
        // post-await ownership checks will then release any acquired lease and abort.
        self.startReservation = nil
        await self.audioCompaction?.forget()
        // Bounded: termination must never hang on a stuck mutation save.
        // Pichi: by the clock, because a sleep takes far longer on a busy Mac.
        while self.isMutatingSession, ContinuousClock.now < mutationDeadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        self.resumeTask?.cancel()
        await self.restoreTask?.value
        let captureStopGeneration = self.operationGeneration ?? self.captureStopHandoff?.generation
        self.captureGeneration = nil
        self.degradeReason = nil
        self.operationGeneration = nil
        let stop = self.stopTask, interruption = self.interruptionTask, retry = self.retryTask
        stop?.cancel(); interruption?.cancel(); retry?.cancel()
        // Join the actual inference owners before a termination manifest or later cleanup can
        // claim the recording is idle. Cancellation never leaves a checkpoint writer detached.
        _ = try? await stop?.value
        await interruption?.value
        _ = try? await retry?.value
        // The joined pipelines no longer write; a title none of their writes carried is saved
        // now, because their callers may not resume before the app exits.
        _ = await self.finishPipelineTitleEdit(afterJoiningPipeline: true)

        guard var session = self.activeSession else {
            await self.flushQueuedPersistence()
            await self.capture.shutdownForTermination()
            await self.tearDownLiveTranscription()
            await self.releaseActivityLease()
            await MeetingTimelineTrace.shared?.finish()
            return
        }

        let wasCapturing = [.preparing, .recording, .recordingDegraded, .stopping].contains(session.state)
        if wasCapturing || session.endedAt == nil,
           let joined = self.takeCaptureStopHandoff(sessionID: session.id, generation: captureStopGeneration)
        {
            Self.apply(joined.result, to: &session)
            if let failure = joined.failure { session.failures.append(failure) }
            // The capture owner has already joined and released this exact Stop. A second
            // stop would discard its facts by returning noActiveCapture.
            await self.capture.shutdownForTermination()
        } else if wasCapturing {
            self.state = .stopping(session.id)
            do {
                let stopResult = try await self.capture.stop(sessionID: session.id)
                Self.apply(stopResult, to: &session)
            } catch {
                if let partialResult = Self.partialStopResult(from: error) {
                    Self.apply(partialResult, to: &session)
                } else {
                    await self.capture.shutdownForTermination()
                    session.endedAt = session.endedAt ?? Date()
                }
                session.failures.append(Self.failure(from: error, domain: .capture, recoverable: true))
            }
        } else {
            await self.capture.shutdownForTermination()
        }
        await self.finishMemoryCheckpointDrain(sessionID: session.id)
        self.mergeLatestMemoryCheckpoint(into: &session)
        await self.tearDownLiveTranscription()

        let retainedResult = session.restoringCompletedResult()
        session = retainedResult ?? session
        if retainedResult == nil { session.state = .interrupted }
        if !session.events.contains(where: { $0.kind == .appTermination }) {
            session.events.append(MeetingSessionEvent(
                id: UUID(),
                occurredAt: Date(),
                kind: .appTermination,
                trackID: nil,
                detail: wasCapturing
                    ? "Capture stopped at app termination; transcription is pending."
                    : retainedResult != nil
                    ? "Retranscription paused at app termination; the previous transcript was kept."
                    : "Transcription paused at app termination and will resume next launch."
            ))
        }
        if retainedResult == nil, Self.shouldQueuePendingAttempt(for: session) {
            session.processingAttempts.append(Self.pendingProcessingAttempt())
        }
        session.updatedAt = Date()
        await self.flushQueuedPersistence()
        do {
            try await self.store.save(session)
        } catch MeetingSessionStoreError.sessionDeleted {
            // Deleted mid-shutdown: don't resurrect it as an interrupted offer.
            self.activeSession = nil
            self.trackHealth = [:]
            self.send(.reset)
            await self.releaseActivityLease()
            await MeetingTimelineTrace.shared?.finish()
            return
        } catch {
            // Preserve today's behavior: reinstall as interrupted despite the save failure.
            self.logFailure(.save, error, " context=termination session=\(session.id)")
        }
        if session.state == .completed {
            self.activeSession = nil
            self.latestCompletedSession = session
            self.send(.restoreResult(session.id))
        } else {
            self.activeSession = session
            self.send(.interrupt(session.id))
        }
        await self.releaseActivityLease()
        await MeetingTimelineTrace.shared?.finish()
    }

    private func performStopAndTranscribe(generation: UUID) async throws -> MeetingSession {
        let stopClock = ContinuousClock.now
        let profileBegan = MeetingPCMRuntimeDiagnostics.beginDetailed(.stopTotal)
        var profileSucceeded = false
        defer { MeetingPCMRuntimeDiagnostics.completedDetailed(.stopTotal, since: profileBegan, succeeded: profileSucceeded) }
        #if DEBUG && os(macOS)
        AudioTopologyDiagnostics.record(.phaseBegin, owner: .meetingCoordinator, queueRole: .mainControl, phase: .coordinatorStop)
        var diagnosticsStopSucceeded = false
        defer {
            AudioTopologyDiagnostics.record(
                .phaseEnd,
                owner: .meetingCoordinator,
                queueRole: .mainControl,
                phase: .coordinatorStop,
                status: diagnosticsStopSucceeded ? 0 : -1
            )
        }
        #endif
        guard self.operationGeneration == generation else { throw CancellationError() }
        guard var session = self.activeSession else { throw MeetingCoordinatorError.noActiveMeeting }
        if self.captureStopHandoff?.sessionID != session.id || self.captureStopHandoff?.generation != generation {
            self.captureStopHandoff = (session.id, generation, nil, nil)
        }
        self.stopRequestedAt = (session.id, Date(), mach_absolute_time())
        self.state = .stopping(session.id)
        session.state = .stopping
        session.updatedAt = Date()
        self.activeSession = session
        let storeBegan = MeetingPCMRuntimeDiagnostics.beginDetailed(.stopInitialStore)
        let detachedRetainedPCM = session.audioStorageMode == .retainedFiles && session.effectiveSpeakerProcessingMode == .streaming
        if detachedRetainedPCM {
            // Capture still owns the microphone. Queue the status update and close
            // capture before waiting for any optional transcript writes.
            self.enqueuePersistence(session)
            MeetingPCMRuntimeDiagnostics.completedDetailed(.stopInitialStore, since: storeBegan, succeeded: true)
        } else {
            await self.flushQueuedPersistence()
            self.mergeLatestMemoryCheckpoint(into: &session)
            let persisted = await self.savePipelineCopy(&session, logging: "stop_initial")
            MeetingPCMRuntimeDiagnostics.completedDetailed(.stopInitialStore, since: storeBegan, succeeded: persisted)
        }

        let stopResult: MeetingCaptureStopResult
        do {
            let began = MeetingPCMRuntimeDiagnostics.beginDetailed(.captureStop)
            var succeeded = false
            defer { MeetingPCMRuntimeDiagnostics.completedDetailed(.captureStop, since: began, succeeded: succeeded) }
            #if DEBUG && os(macOS)
            AudioTopologyDiagnostics.record(.phaseBegin, owner: .meetingCoordinator, queueRole: .mainControl, phase: .captureStop)
            #endif
            stopResult = try await self.capture.stop(sessionID: session.id)
            self.preserveCaptureStopHandoff(stopResult, sessionID: session.id, generation: generation)
            succeeded = true
            #if DEBUG && os(macOS)
            AudioTopologyDiagnostics.record(.phaseEnd, owner: .meetingCoordinator, queueRole: .mainControl, phase: .captureStop)
            #endif
        } catch {
            #if DEBUG && os(macOS)
            AudioTopologyDiagnostics.record(.phaseEnd, owner: .meetingCoordinator, queueRole: .mainControl, phase: .captureStop, status: -1)
            #endif
            if let partial = Self.partialStopResult(from: error) {
                self.preserveCaptureStopHandoff(partial, sessionID: session.id, generation: generation,
                    failure: Self.failure(from: error, domain: .capture, recoverable: true))
            }
            await self.handleStopFailure(error, session: session, generation: generation)
            throw error
        }
        let teardownBegan = MeetingPCMRuntimeDiagnostics.beginDetailed(.liveTeardown)
        await self.finishRetainedPCMDelivery()
        await self.tearDownLiveTranscription()
        MeetingPCMRuntimeDiagnostics.completedDetailed(.liveTeardown, since: teardownBegan)
        guard self.operationGeneration == generation else { throw CancellationError() }
        if Task.isCancelled {
            let stopped = MeetingCaptureError.captureStopFailed("Meeting processing was cancelled after capture stopped.", partialResult: stopResult)
            await self.handleStopFailure(stopped, session: session, generation: generation)
            throw CancellationError()
        }
        self.captureGeneration = nil
        self.degradeReason = nil
        // A deferral can be admitted while the first teardown awaits a different
        // owner. Freeze capture admission, then join the last owned cleanup.
        await self.joinPendingSpeechTeardown()
        let deferredByEvent = self.activeSession?.events.contains(where: { $0.kind == .liveTranscriptionDeferred }) == true
        let joinedDeferredPCM = detachedRetainedPCM && (stopResult.transcriptionDeferred || deferredByEvent)
        // The deferral event already joins the live owner in teardown. A Stop receipt
        // without that event still owns the same join before any saved-audio replay.
        if joinedDeferredPCM, !deferredByEvent { await self.processing.cancelMemoryAudio(sessionID: session.id) }
        if detachedRetainedPCM { await self.flushQueuedPersistence() }
        self.mergeLatestMemoryCheckpoint(into: &session)
        self.memoryCheckpointGeneration = nil
        Self.apply(stopResult, to: &session)
        self.reportRecordingFinished(session, stop: .stopped)
        session.state = .processing
        session.processingAttempts.append(Self.pendingProcessingAttempt())
        session.updatedAt = Date()
        self.applyPipelineTitleEdit(to: &session)
        self.carryLiveNotes(into: &session)
        self.activeSession = session
        self.trackHealth = Dictionary(uniqueKeysWithValues: session.audioTracks.map { ($0.kind, $0.health) })
        await self.savePipelineCopy(&session, logging: "stop_processing")
        let liveDeferred = session.audioStorageMode != .memoryOnly
            && session.events.contains(where: { $0.kind == .liveTranscriptionDeferred })
        // A shed interval is in the saved audio too. The live attempt has consumed all its
        // admitted input by now: join it and take the same single pass a deferral takes.
        // Without saved audio the live result stays and is marked partial.
        let shedSavedPCM = detachedRetainedPCM && !joinedDeferredPCM && session.hasRetryableAudio
            && (stopResult.liveAudioShed || self.liveAudioShedSessionID == session.id)
        if shedSavedPCM { await self.processing.cancelMemoryAudio(sessionID: session.id) }
        let recoverSavedPCM = shedSavedPCM || (joinedDeferredPCM && liveDeferred && session.hasRetryableAudio)
        // The microphone is closed and the audio saved, so the next recording may start already while this
        // one's audio is prepared, long before the pipeline reports its first stage.
        self.send(.process(session.id, .saving))
        let processed = try await self.process(
            session,
            generation: generation,
            retainedLanguage: session.languageCode,
            hadVisibleTranscript: false,
            // Only streaming reuses the live attempt, so only it can inherit a live coverage gap.
            liveCoverageIncomplete: !recoverSavedPCM && session.effectiveSpeakerProcessingMode == .streaming &&
                (stopResult.liveCoverageIncomplete || session.events.contains { $0.kind == .transcriptCoverageIncomplete }),
            deferFailedLiveTranscription: liveDeferred && !recoverSavedPCM,
            recoveringCapturedAudio: recoverSavedPCM,
            nameCallSpeakers: stopResult.nameCallSpeakers
        )
        profileSucceeded = true
        #if DEBUG && os(macOS)
        diagnosticsStopSucceeded = true
        #endif
        let elapsed = stopClock.duration(to: .now).components
        let milliseconds = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1_000_000_000_000_000
        self.processingLogger("Meeting stop_to_ready session=\(processed.id) mode=\(processed.effectiveSpeakerProcessingMode.rawValue) tracks=\(processed.audioTracks.count) elapsedMs=\(Int(milliseconds)) transcriptComplete=\(processed.transcriptIsComplete == true) resourcesHandedBack=true")
        return processed
    }

    private func mergeLatestMemoryCheckpoint(into session: inout MeetingSession) {
        // Even a file-only recording can receive writer events while Stop is suspended.
        guard session.state == .stopping || Self.usesPCMProcessing(session),
              let latest = self.activeSession, latest.id == session.id else { return }
        // Checkpoint state is authoritative for the transcript and all session metadata.
        // Preserve only physical stop facts and terminal additions from this caller's copy.
        let capturedTracks = session.audioTracks
        let captureTimebase = session.timebase
        let endedAt = session.endedAt
        let state = session.state
        let events = session.events
        let failures = session.failures
        let wasIncomplete = session.transcriptIsComplete == false
        session = latest
        if wasIncomplete { session.transcriptIsComplete = false }
        // Before the physical receipt, take new track health and chunks from the live copy.
        // After it, keep the caller's final capture facts.
        if state != .stopping || endedAt != nil {
            if !capturedTracks.isEmpty { session.audioTracks = capturedTracks }
            if captureTimebase.firstPresentationTime != nil { session.timebase = captureTimebase }
        }
        session.endedAt = endedAt ?? session.endedAt
        session.state = state
        let eventIDs = Set(session.events.map(\.id))
        session.events.append(contentsOf: events.filter { !eventIDs.contains($0.id) })
        let failureIDs = Set(session.failures.map(\.id))
        session.failures.append(contentsOf: failures.filter { !failureIDs.contains($0.id) })
    }

    private func finishMemoryCheckpointDrain(sessionID: MeetingSessionID) async {
        await self.processing.cancelMemoryAudio(sessionID: sessionID)
        await self.finishRetainedPCMDelivery()
        self.memoryCheckpointGeneration = nil
    }

    private func publishLiveTranscript(_ snapshot: MeetingLiveTranscriptSnapshot, generation: UUID, redactor: (any TranscriptTextRedacting)?) {
        guard let redactor else {
            self.liveTranscript = snapshot
            self.reconcilePendingSpeech()
            return
        }
        self.livePrivacyPublication.submit(snapshot, generation: generation, using: redactor,
            latestSnapshot: { [weak self] in
                guard let self, self.captureGeneration == generation else { return nil }
                return self.liveTranscriptionCoordinator?.latestSnapshot()
            }, publish: { [weak self] safe, generation in
                guard let self, self.liveTranscriptionCoordinator != nil,
                      self.liveTranscript.accepts(safe, generation: generation, activeGeneration: self.captureGeneration) else { return }
                self.liveTranscript = safe
                self.reconcilePendingSpeech()
                if let trace = MeetingTimelineTrace.shared {
                    // Only accepted, privacy-filtered partials supply source metadata here.
                    // The two capture sources bound this metadata work independently of history.
                    for source in [MeetingLiveSpeaker.you, .them] {
                        guard let partial = self.liveTranscript.partials[source] else { continue }
                        trace.record("protected_live_publication", fields: [
                            "sessionID": self.activeSession?.id.uuidString ?? "unavailable",
                            "generation": generation.uuidString,
                            "stage": "redacted-live-snapshot", "source": source == .you ? "you" : "them",
                            "transcriptRevision": String(self.liveTranscript.revision), "partialPresent": "true",
                            "partialID": partial.id.uuidString, "sourceStartSeconds": String(partial.start),
                            "sourceEndSeconds": partial.end.map { String($0) } ?? "unavailable",
                            "utf16Count": String(partial.text.utf16.count),
                            "publicationScope": "accepted-coordinator-assignment-not-render-frame"])
                    }
                }
            }, failed: { [weak self] generation in
                guard let self, self.captureGeneration == generation else { return }
                self.handleCaptureEvent(.interrupted(kind: self.activeSession?.audioStorageMode == .memoryOnly ? .captureStoppedUnexpectedly : .liveTranscriptionDeferred,
                    trackID: nil, detail: AppLocalization.text("Audio recording continues. Live transcription will be retried later.")), generation: generation)
            })
    }

    /// The durable protected transcript is the reading history, not an inference window.
    /// Construct the contextual projection away from the UI executor; only this already
    /// privacy-filtered value may be handed to the caption renderer.
    nonisolated static func protectedLiveHistory(session: MeetingSession, revision: UInt64,
                                 preview: MeetingLivePartial?, previewSource: MeetingLiveSpeaker = .you,
                                 otherPartials: [MeetingLiveSpeaker: MeetingLivePartial] = [:]) async throws -> MeetingLiveTranscriptSnapshot {
        let projection = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let reading = MeetingTranscriptExporter.speakerPresentations(in: session)
            var result = MeetingLiveTranscriptSnapshot.empty
            result.revision = revision
            let kinds = Dictionary(uniqueKeysWithValues: session.audioTracks.map { ($0.id, $0.kind) })
            result.partials = otherPartials
            result.utterances = session.transcriptSegments.enumerated().filter {
                !$0.element.isEcho && reading[$0.element.id] != nil
            }.sorted {
                ($0.element.start, $0.element.end, $0.offset) < ($1.element.start, $1.element.end, $1.offset)
            }.map { _, segment in
                MeetingLiveUtterance(id: segment.id, speaker: kinds[segment.sourceTrackID] == .applicationAudio ? .them : .you, text: segment.text,
                    start: segment.start.seconds, end: segment.end.seconds,
                    participant: reading[segment.id])
            }
            let readablePreview = preview.flatMap { value in
                MeetingTranscriptSegment.textContainsLexicalContent(value.text) || value.containsPrivacyReplacement ? value : nil
            }
            result = result.settingPartial(readablePreview, for: previewSource)
            result.availability = .available
            try Task.checkCancellation()
            return result
        }
        return try await withTaskCancellationHandler {
            let result = try await projection.value
            try Task.checkCancellation()
            return result
        } onCancel: { projection.cancel() }
    }

    private func applyMemoryTranscript(_ batch: MeetingPCMTranscriptBatch, sessionID: UUID, generation: UUID) throws -> MeetingSession {
        guard self.memoryCheckpointGeneration == generation, var session = self.activeSession, session.id == sessionID else { throw CancellationError() }
        if let track = batch.sourceTrack, !session.audioTracks.contains(where: { $0.id == track.id }) { session.audioTracks.append(track) }
        var indices = batch.storedPositions(in: session.transcriptSegments)
        for segment in batch.segments {
            if let index = indices[segment.id] {
                if segment.revision >= session.transcriptSegments[index].revision { session.transcriptSegments[index] = segment }
            } else {
                indices[segment.id] = session.transcriptSegments.count
                session.transcriptSegments.append(segment)
            }
        }
        // Resolve against the latest protected word after insertions. Acoustic revisions
        // cannot replace its text, native times, redaction marker or user speaker aliases.
        for revision in batch.speakerRevisions {
            guard let index = indices[revision.segmentID] else {
                throw MeetingPCMTranscriptBatch.SpeakerRevisionFailure.identityMismatch
            }
            try revision.apply(to: &session.transcriptSegments[index])
        }
        for revision in batch.echoRevisions {
            // A protected lexical tail may not have published this raw word yet. The
            // attempt reapplies its latest echo decision when that word is admitted.
            guard let index = indices[revision.segmentID] else { continue }
            session.transcriptSegments[index].isLikelyEcho = revision.isLikelyEcho
        }
        session.speakers = batch.mergingSpeakers(into: session.speakers)
        session.transcriptTimeDomain = .meetingRelative
        session.transcriptIsComplete = (session.transcriptIsComplete ?? true) && batch.isComplete
        session.updatedAt = Date()
        self.activeSession = session
        return session
    }

    private func checkpointMemoryTranscript(_ batch: MeetingPCMTranscriptBatch, sessionID: UUID, generation: UUID) async throws {
        _ = try self.applyMemoryTranscript(batch, sessionID: sessionID, generation: generation)
        await self.persistence.flush()
        guard self.memoryCheckpointGeneration == generation, let latest = self.activeSession,
              latest.id == sessionID else { throw CancellationError() }
        // Capture events can update coverage and state while queued persistence drains.
        // Save and project that latest owned snapshot, not this batch's pre-flush copy.
        // Inference owns a bounded audio/context window. The UI owns the complete
        // protected reading history, so earlier participants do not disappear while
        // recording. Projection is pure and joined off the main actor.
        let revisionBeforeProjection = self.liveTranscript.revision
        let partialsBeforeProjection = self.liveTranscript.partials
        let committingSource: MeetingLiveSpeaker? = batch.sourceTrack.map { $0.kind == .applicationAudio ? .them : .you }
        // Start the pure projection while the store writes the same immutable snapshot.
        // The child is joined on every exit. Only a successful save can publish or acknowledge.
        let preview = committingSource == nil ? partialsBeforeProjection[.you] : batch.livePreview
        async let projection = Self.protectedLiveHistory(
            session: latest,
            revision: revisionBeforeProjection + 1,
            preview: preview,
            previewSource: committingSource ?? .you,
            otherPartials: partialsBeforeProjection
        )
        try await self.store.save(latest)
        var snapshot = try await projection
        guard self.memoryCheckpointGeneration == generation, self.activeSession?.id == sessionID else {
            throw CancellationError()
        }
        // A newer safe preview may arrive while the pure reading projection runs.
        // Publishing durable history must not roll that preview or revision backward.
        snapshot = snapshot.preservingConcurrentPartials(from: self.liveTranscript,
            since: partialsBeforeProjection, committing: committingSource)
        snapshot.revision = self.liveTranscript.revision + 1
        snapshot.endsRecording = self.hasEveryPCMSourceEnded
        self.liveTranscript = snapshot
        self.reconcilePendingSpeech()
        MeetingTimelineTrace.shared?.record("protected_publication", fields: ["sessionID": sessionID.uuidString,
            "transcriptRevision": String(snapshot.revision), "insertedWords": String(batch.segments.count),
            "revisedWords": String(batch.speakerRevisions.count),
            "protectedThroughSample": batch.protectedSourceThroughSample.map(String.init) ?? "unavailable"])
        // The strict runtime acknowledges a physical source prefix only after ASR,
        // attribution and privacy have admitted it. Publish that protected history
        // first; acoustic progress or a provisional preview cannot retire waves.
        if let through = batch.protectedSourceThroughSample,
           let track = batch.sourceTrack,
           self.activeSession?.audioTracks.contains(where: { $0.id == track.id }) == true,
           let capture = self.pendingSpeechCapture {
            self.pendingSpeech = capture.acknowledgeProtectedSource(
                source: track.kind == .microphone ? .you : .them, throughSample: through, transcriptRevision: snapshot.revision)
        }
        if !batch.protectedSourceIntervals.isEmpty, let track = batch.sourceTrack,
           self.activeSession?.audioTracks.contains(where: { $0.id == track.id }) == true,
           let capture = self.pendingSpeechCapture {
            self.pendingSpeech = capture.acknowledgeProtectedIntervals(
                source: track.kind == .microphone ? .you : .them,
                intervals: batch.protectedSourceIntervals, transcriptRevision: snapshot.revision)
        }
    }

    private func acceptRetainedPCM(_ event: MeetingProtectedPCMDelivery.Event, sessionID: UUID, generation: UUID) throws {
        guard self.memoryCheckpointGeneration == generation, self.activeSession?.id == sessionID else { throw CancellationError() }
        switch event {
        case let .checkpoint(batch):
            // A silent or still-held window stores nothing: it only acknowledges measured
            // source time. Its cost must not grow with the meeting, so it takes no segment
            // index, no queued whole-session write and no rebuilt reading history.
            let storesNothing = self.retainedPCMStoresNothing(batch)
            if !storesNothing {
                let claimedComplete = self.activeSession?.transcriptIsComplete
                let session = try self.applyMemoryTranscript(batch, sessionID: sessionID, generation: generation)
                // A newer queued snapshot already contains all admitted words and revisions.
                // Words alone share writes; a changed completeness claim is stored at once.
                if session.state != .preparing {
                    if session.transcriptIsComplete == claimedComplete { self.persistence.enqueueLiveText(session) }
                    else { self.enqueuePersistence(session) }
                }
            }
            guard self.canShowRetainedPCM(generation: generation) else { return }
            // The shown history already holds every stored word when nothing was stored
            // and no projection is running or owed. A window behind a pending projection
            // keeps its order: its acknowledgement follows the words shown before it.
            let historyIsCurrent = storesNothing && self.retainedPCMProjection == nil
                && !self.retainedPCMDisplayDirty && self.liveTranscript.availability == .available
            if let kind = batch.sourceTrack?.kind {
                let source: MeetingLiveSpeaker = kind == .microphone ? .you : .them
                let preview = batch.livePreview.flatMap { value in
                    MeetingTranscriptSegment.textContainsLexicalContent(value.text) || value.containsPrivacyReplacement ? value : nil
                }
                self.stageRetainedPCMPartial(preview, for: source)
                if batch.protectedSourceThroughSample != nil || !batch.protectedSourceIntervals.isEmpty {
                    self.retainedPCMAcknowledgements[source, default: .init()].append(batch)
                }
                if historyIsCurrent {
                    let shown = self.liveTranscript.settingPartial(preview, for: source)
                    if shown.partials != self.liveTranscript.partials { self.showRetainedPCM(shown) }
                }
            }
            if historyIsCurrent {
                let acknowledgements = self.retainedPCMAcknowledgements
                self.retainedPCMAcknowledgements.removeAll(keepingCapacity: true)
                self.acknowledgeRetainedPCM(acknowledgements)
                return
            }
            self.retainedPCMDisplayDirty = true
            if self.retainedPCMProjection == nil {
                self.retainedPCMProjection = Task { [weak self] in
                    await self?.projectRetainedPCM(sessionID: sessionID, generation: generation)
                }
            }
        case let .preview(kind, partial):
            guard self.canShowRetainedPCM(generation: generation) else { return }
            let source: MeetingLiveSpeaker = kind == .microphone ? .you : .them
            if partial?.endsRecording == true { self.endedPCMSources.insert(source) }
            self.stageRetainedPCMPartial(partial, for: source)
            // Preview-only changes never rebuild the reading history. The projection
            // owner publishes any newer preview once its corresponding history is ready.
            if self.retainedPCMProjection == nil {
                let preview = self.liveTranscript.settingPartial(partial, for: source)
                self.showRetainedPCM(preview)
            }
        }
    }

    /// Whether applying the batch would leave the stored session as it is. Track, words,
    /// revisions, speakers, time domain and the completeness claim are everything
    /// `applyMemoryTranscript` writes besides the change stamp.
    private func retainedPCMStoresNothing(_ batch: MeetingPCMTranscriptBatch) -> Bool {
        guard batch.segments.isEmpty, batch.speakerRevisions.isEmpty, batch.echoRevisions.isEmpty,
              let session = self.activeSession, session.transcriptTimeDomain == .meetingRelative,
              session.transcriptIsComplete == ((session.transcriptIsComplete ?? true) && batch.isComplete)
        else { return false }
        if let track = batch.sourceTrack, !session.audioTracks.contains(where: { $0.id == track.id }) { return false }
        return batch.mergingSpeakers(into: session.speakers) == session.speakers
    }

    private func acknowledgeRetainedPCM(_ acknowledgements: [MeetingLiveSpeaker: PCMDisplayAcknowledgement]) {
        guard let capture = self.pendingSpeechCapture else { return }
        for (source, acknowledgement) in acknowledgements {
            if let through = acknowledgement.throughSample {
                self.pendingSpeech = capture.acknowledgeProtectedSource(source: source,
                    throughSample: through, transcriptRevision: self.liveTranscript.revision)
            }
            if !acknowledgement.intervals.isEmpty {
                self.pendingSpeech = capture.acknowledgeProtectedIntervals(source: source,
                    intervals: acknowledgement.intervals, transcriptRevision: self.liveTranscript.revision)
            }
        }
    }

    private func stageRetainedPCMPartial(_ partial: MeetingLivePartial?, for source: MeetingLiveSpeaker) {
        var snapshot = MeetingLiveTranscriptSnapshot.empty
        snapshot.partials = self.retainedPCMPartials
        self.retainedPCMPartials = snapshot.settingPartial(partial, for: source).partials
    }

    /// Stop closes the microphone first: what is recognized after that still belongs to the live text.
    private func canShowRetainedPCM(generation: UUID) -> Bool {
        guard self.captureGeneration == generation, let session = self.activeSession,
              self.isRecording || self.state == .stopping(session.id) else { return false }
        return !session.events.contains { $0.kind == .liveTranscriptionDeferred }
    }

    /// The shown text holds the last words of the recording when every track has given its own.
    private var hasEveryPCMSourceEnded: Bool {
        !self.endedPCMSources.isEmpty && self.activeSession?.audioTracks.allSatisfy {
            self.endedPCMSources.contains($0.kind == .microphone ? .you : .them)
        } == true
    }

    private func showRetainedPCM(_ value: MeetingLiveTranscriptSnapshot) {
        var snapshot = value
        snapshot.revision = self.liveTranscript.revision + 1
        snapshot.availability = .available
        snapshot.endsRecording = self.hasEveryPCMSourceEnded
        self.liveTranscript = snapshot
        self.reconcilePendingSpeech()
    }

    private func projectRetainedPCM(sessionID: UUID, generation: UUID) async {
        defer { self.retainedPCMProjection = nil }
        while self.retainedPCMDisplayDirty, !Task.isCancelled, self.canShowRetainedPCM(generation: generation),
              let session = self.activeSession, session.id == sessionID {
            self.retainedPCMDisplayDirty = false
            let partials = self.retainedPCMPartials
            let acknowledgements = self.retainedPCMAcknowledgements
            self.retainedPCMAcknowledgements.removeAll(keepingCapacity: true)
            guard var snapshot = try? await Self.protectedLiveHistory(
                session: session, revision: 0, preview: nil
            ), !Task.isCancelled, self.canShowRetainedPCM(generation: generation) else { return }
            snapshot.partials = self.retainedPCMDisplayDirty ? partials : self.retainedPCMPartials
            self.showRetainedPCM(snapshot)
            self.acknowledgeRetainedPCM(acknowledgements)
        }
    }

    private func finishRetainedPCMDelivery() async {
        guard let delivery = self.retainedPCMDelivery else { return }
        // Stop waits for already admitted protected text and for the one projection that shows it.
        // Capture is closed by now, so a long history holds up neither the microphone nor its files.
        await delivery.finish()
        await self.retainedPCMProjection?.value
        guard self.retainedPCMDelivery === delivery else { return }
        self.retainedPCMDelivery = nil
        self.retainedPCMDisplayDirty = false
        self.retainedPCMPartials.removeAll()
        self.retainedPCMAcknowledgements.removeAll()
    }

    private func reconcilePendingSpeech() {
        guard let capture = self.pendingSpeechCapture else { return }
        self.pendingSpeech = capture.reconcile(visible: self.liveTranscript)
        self.logPendingSpeechState("caption_snapshot_published")
    }

    /// Capture event time before the logger queue runs. Only bounded IDs, timings
    /// and character counts are retained by the asynchronous diagnostic closure.
    private func logPendingSpeechState(_ event: String, incomingRevision: UInt64? = nil,
                                       incomingCaptureID: UUID? = nil) {
        guard DebugLogger.diagnosticsEnabled else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        let captureID = self.pendingSpeechDiagnosticID?.uuidString ?? "none"
        let incomingID = incomingCaptureID?.uuidString ?? captureID
        let generation = self.captureGeneration?.uuidString ?? "none"
        let pendingRevision = self.pendingSpeech.revision
        let pendingIDs = self.pendingSpeech.tokens.map(\.id)
        let transcriptRevision = self.liveTranscript.revision
        let rowCount = self.liveTranscript.utterances.count
        let rows = self.liveTranscript.utterances.suffix(8).map {
            (id: $0.id, start: $0.start, end: $0.end,
             incomplete: $0.hasIncompleteTextCoverage, characters: $0.text.utf16.count)
        }
        let partials = self.liveTranscript.partials.values.prefix(2).map {
            (id: $0.id, start: $0.start, end: $0.end, characters: $0.text.utf16.count)
        }
        DebugLogger.shared.logLazy(level: .debug, source: "MeetingPendingSpeech") {
            func time(_ value: TimeInterval?) -> String { value.map { String(format: "%.6f", $0) } ?? "none" }
            let rowFields = rows.map {
                "\($0.id.uuidString):\(time($0.start))-\(time($0.end)):utf16=\($0.characters):incomplete=\($0.incomplete)"
            }.joined(separator: ",")
            let partialFields = partials.map {
                "\($0.id.uuidString):\(time($0.start))-\(time($0.end)):utf16=\($0.characters)"
            }.joined(separator: ",")
            return "event=\(event) eventUptime=\(time(uptime)) captureID=\(captureID) incomingCaptureID=\(incomingID) "
                + "generation=\(generation) incomingRevision=\(incomingRevision.map(String.init) ?? "none") "
                + "pendingRevision=\(pendingRevision) transcriptRevision=\(transcriptRevision) rowCount=\(rowCount) "
                + "pendingIDs=[\(pendingIDs.map(String.init).joined(separator: ","))] recentRows=[\(rowFields)] partials=[\(partialFields)]"
        }
    }

    private func process(
        _ inputSession: MeetingSession,
        generation: UUID,
        retainedLanguage: String,
        hadVisibleTranscript: Bool,
        replacingResult: Bool = false,
        requestedLanguageCode: String? = nil,
        liveCoverageIncomplete: Bool = false,
        deferFailedLiveTranscription: Bool = false,
        recoveringCapturedAudio: Bool = false,
        nameCallSpeakers: (@Sendable (inout MeetingSession) -> Void)? = nil
    ) async throws -> MeetingSession {
        self.pipelineRun = (
            languageCode: requestedLanguageCode == retainedLanguage ? nil : requestedLanguageCode,
            reusesLiveText: requestedLanguageCode == nil && !recoveringCapturedAudio && Self.usesPCMProcessing(inputSession)
        )
        defer { self.pipelineRun = nil }
        let diagnosticStarted = ContinuousClock.now
        var diagnosticStage = MeetingProcessingStage.pending
        var diagnosticOutcome = MeetingProcessingOutcome.failed
        var diagnosticFailureCode: String?
        var handbackDuration: Duration?
        defer {
            let elapsed = diagnosticStarted.duration(to: .now).components
            let elapsedMs = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
            var line = "Meeting processing outcome=\(diagnosticOutcome.rawValue) session=\(inputSession.id) stage=\(diagnosticStage.rawValue) elapsedMs=\(elapsedMs)"
            if let duration = handbackDuration?.components {
                let handbackMs = duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000
                line += " handbackMs=\(handbackMs)"
            }
            if let code = diagnosticFailureCode, inputSession.piiRedactionEnabled != true {
                // One bounded line; never add meeting titles, transcripts or audio contents.
                line += " errorCode=\(code)"
                self.processingFailureCodesLogged &+= 1
            }
            self.processingLogger(line)
            self.activityReporter(.processingFinished(
                MeetingRecordingFacts(inputSession),
                outcome: diagnosticOutcome,
                stage: diagnosticStage,
                trigger: requestedLanguageCode == nil ? .afterRecording : .retry
            ))
        }
        #if DEBUG && os(macOS)
        AudioTopologyDiagnostics.record(.phaseBegin, owner: .meetingCoordinator, queueRole: .mainControl, phase: .processing)
        var diagnosticsProcessingSucceeded = false
        defer {
            AudioTopologyDiagnostics.record(
                .phaseEnd,
                owner: .meetingCoordinator,
                queueRole: .mainControl,
                phase: .processing,
                status: diagnosticsProcessingSucceeded ? 0 : -1
            )
        }
        #endif
        var session = inputSession
        var savedResultAttemptID: UUID?
        do {
            if deferFailedLiveTranscription {
                // The Stop receipt can arrive before the live failure callback. Join the old PCM
                // owner here too, so only an explicit retry can start file-backed inference.
                await self.processing.cancelMemoryAudio(sessionID: session.id)
                guard self.operationGeneration == generation else { throw CancellationError() }
                try Task.checkCancellation()
                guard session.hasRetryableAudio else { throw MeetingCoordinatorError.noRecoverableAudio }
                guard session.transcriptSegments.contains(where: { !$0.isEcho && $0.hasReadableContent }) else {
                    throw MeetingCoordinatorError.retainedTranscriptionDeferred
                }
                // Only privacy-admitted checkpoints are in the manifest. Expose that exact text
                // as an interrupted result, without completing an ASR attempt or expiring audio.
                session.state = .interrupted
                session.transcriptIsComplete = false
                session.updatedAt = Date()
                if let index = session.processingAttempts.indices.last {
                    session.processingAttempts[index].completedAt = session.updatedAt
                    session.processingAttempts[index].errorCode = "liveTranscriptionDeferred"
                }
                // A final capture callback can enqueue an older manifest while Stop is draining.
                await self.flushQueuedPersistence()
                guard self.operationGeneration == generation else { throw CancellationError() }
                try Task.checkCancellation()
                try await self.savePipelineCopy(&session)
                guard self.operationGeneration == generation else { throw CancellationError() }
                self.publishRetryOutcome(session, failure: nil)
                await self.releaseActivityLease()
                await MeetingTimelineTrace.shared?.finish()
                diagnosticOutcome = .partial
                return session
            }
            let sessionDirectory = try await self.store.sessionDirectory(for: session.id)
            var processingSession = session
            processingSession.languageCode = requestedLanguageCode ?? session.languageCode
            // A recording saved without participants gets them when it is processed again. Until the new
            // transcript is saved, the stored one keeps saying that it has none.
            if requestedLanguageCode != nil, session.speakerLabelsEnabled == false, self.settings.meetingSpeakerLabelsEnabled,
               CPUArchitecture.isAppleSilicon {
                processingSession.speakerLabelsEnabled = true
                // Recognized anew with the current model: the files the recording used may be gone by now.
                processingSession.recordingBackendID = nil
                processingSession.recordingASRModel = nil
                processingSession.recordingASRArtifactFingerprint = nil
            }
            var result = try await MeetingModelContext.$deliversResultFirst.withValue(true) {
                try await self.processing.process(
                    session: processingSession,
                    sessionDirectory: sessionDirectory
                ) { [weak self] stage in
                    guard self?.operationGeneration == generation else { return }
                    diagnosticStage = stage
                    self?.updateProcessingStage(stage, generation: generation)
                }
            }
            guard self.operationGeneration == generation,
                  !Task.isCancelled || result.postProcessing != nil
            else {
                throw CancellationError()
            }
            // A live recognizer can finish all its accepted input while a retired route
            // withheld other captured frames. A later explicit file retry has fresh coverage.
            if liveCoverageIncomplete { result.isComplete = false }
            session.languageCode = processingSession.languageCode
            session.speakerLabelsEnabled = processingSession.speakerLabelsEnabled
            var completedAttempt = result.attempt
            if requestedLanguageCode != nil { completedAttempt.languageCode = processingSession.languageCode }
            completedAttempt.retainedTranscriptLanguageCode = nil
            session.speakers = result.speakers
            session.transcriptSegments = result.segments
            session.postProcessing = result.postProcessing
            session.transcriptCoverageGaps = result.coverageGaps.isEmpty ? nil : result.coverageGaps
            // Canonical attempts carry a sidecar that was already written and read-back verified
            // by the pipeline; legacy attempts leave this nil. The reference only becomes durable
            // with the session save below, and the checkpoint survives until that save succeeds.
            session.resultSidecarReference = result.resultSidecarReference
            let discardedMemoryPCM = session.audioStorageMode == .memoryOnly && session.transcriptIsComplete == false
                && session.events.contains(where: { $0.kind == .writerBackpressure })
            let lostCaptureInput = session.audioTracks.contains { $0.health.droppedSampleCount > 0 }
            session.transcriptIsComplete = lostCaptureInput ? false : ((result.resultSidecarReference != nil || Self.usesPCMProcessing(session))
                ? result.isComplete && !discardedMemoryPCM : nil)
            if result.resultSidecarReference != nil || Self.usesPCMProcessing(session) {
                session.transcriptTimeDomain = .meetingRelative
            }
            session.processingAttempts.removeAll {
                $0.completedAt == nil && $0.id != result.attempt.id
            }
            if let index = session.processingAttempts.lastIndex(where: { $0.id == result.attempt.id }) {
                session.processingAttempts[index] = completedAttempt
            } else {
                session.processingAttempts.append(completedAttempt)
            }
            if !result.skippedChunkIDs.isEmpty {
                session.events.append(MeetingSessionEvent(
                    id: UUID(),
                    occurredAt: Date(),
                    kind: .writerFailure,
                    trackID: nil,
                    detail: "\(result.skippedChunkIDs.count) audio chunk(s) could not be read and were skipped."
                ))
                let skipped = Set(result.skippedChunkIDs)
                for trackIndex in session.audioTracks.indices {
                    for chunkIndex in session.audioTracks[trackIndex].chunks.indices
                        where skipped.contains(session.audioTracks[trackIndex].chunks[chunkIndex].id)
                    {
                        session.audioTracks[trackIndex].chunks[chunkIndex].finalizationState = .failed
                    }
                }
            }
            // This is the current transcript's status, not a permanent capture interruption.
            session.events.removeAll { $0.kind == .transcriptCoverageIncomplete }
            if !result.coverageGaps.isEmpty {
                let excludedSeconds = result.coverageGaps.reduce(0.0) { total, gap in
                    total + max(0, gap.end - gap.start)
                }
                let allUnprotectedMicrophone = result.coverageGaps.allSatisfy {
                    $0.reason == .unprotectedMicrophone
                }
                let allMicrophoneAdmission = result.coverageGaps.allSatisfy {
                    $0.reason == .unprotectedMicrophone || $0.reason == .inadmissibleCaptureEra
                }
                session.events.append(MeetingSessionEvent(
                    id: UUID(),
                    occurredAt: Date(),
                    kind: .transcriptCoverageIncomplete,
                    trackID: result.coverageGaps.first?.trackID,
                    detail: allUnprotectedMicrophone
                        ? String(
                            format: "%.1f seconds of unprotected microphone audio were excluded from the transcript.",
                            excludedSeconds
                        )
                        : allMicrophoneAdmission
                        ? String(
                            format: "%.1f seconds of microphone audio were excluded because capture admission was not verified.",
                            excludedSeconds
                        )
                        : String(
                            format: "%.1f seconds of meeting audio have no transcript coverage.",
                            excludedSeconds
                        )
                ))
            }
            // Input dropped before the writer is missing from the saved audio as well, so no
            // later pass or retry can cover it, and the receipt must not promise that.
            if !result.isComplete || lostCaptureInput, result.coverageGaps.isEmpty {
                let detail: String
                if lostCaptureInput {
                    detail = "Some captured audio was lost before it reached the saved recording."
                } else if liveCoverageIncomplete {
                    detail = session.hasRetryableAudio
                        ? AppLocalization.text("Transcription can be retried from the saved audio.")
                        : AppLocalization.text("Some recorded audio was not transcribed.")
                } else {
                    detail = "Some recognized text could not be safely placed on the meeting timeline."
                }
                session.events.append(MeetingSessionEvent(
                    id: UUID(),
                    occurredAt: Date(),
                    kind: .transcriptCoverageIncomplete,
                    trackID: nil,
                    detail: detail
                ))
            }
            await self.finalizeCalendarContext(&session)
            guard self.operationGeneration == generation else { throw CancellationError() }
            MeetingCalendarSpeakerNamer.applyNames(to: &session)
            if !Task.isCancelled { nameCallSpeakers?(&session) }
            session.state = .completed
            // A title the user set meanwhile is not default, so automatic naming keeps it.
            self.applyPipelineTitleEdit(to: &session)
            session = await MeetingAutomaticNaming.applyingInBackground(to: session)
            guard self.operationGeneration == generation,
                  !Task.isCancelled || result.postProcessing != nil else { throw CancellationError() }
            session.updatedAt = Date()
            do {
                let began = MeetingPCMRuntimeDiagnostics.beginDetailed(.resultPersist)
                var succeeded = false
                defer { MeetingPCMRuntimeDiagnostics.completedDetailed(.resultPersist, since: began,
                    samples: session.transcriptSegments.count, succeeded: succeeded) }
                await self.flushQueuedPersistence()
                guard self.operationGeneration == generation,
                      !Task.isCancelled || result.postProcessing != nil else { throw CancellationError() }
                let resultID = completedAttempt.id
                try await self.savePipelineCopy(&session) {
                    savedResultAttemptID = resultID
                    // Termination joins this write after invalidating the generation. Give its
                    // active copy only the replacement ID, never the unaccepted transcript.
                    guard var active = self.activeSession, active.id == inputSession.id,
                          active.profileOwnership == inputSession.profileOwnership,
                          let index = active.processingAttempts.indices.last,
                          active.processingAttempts[index].id == inputSession.processingAttempts.last?.id,
                          active.processingAttempts[index].id != resultID else { return }
                    active.processingAttempts[index].id = resultID
                    self.activeSession = active
                }
                succeeded = true
            }
            guard self.operationGeneration == generation,
                  !Task.isCancelled || result.postProcessing != nil else { throw CancellationError() }
            // Capture first-completion consent before publishing the result or releasing the audio lease.
            // A processing pass put aside for a recording has no prior result to replace.
            for hook in self.hooks {
                if replacingResult { hook.meetingEdited(session.id) }
                else { hook.meetingFinished(session, in: sessionDirectory) }
            }
            let publishBegan = MeetingPCMRuntimeDiagnostics.beginDetailed(.resultPublish)
            self.removeCheckpoint(sessionDirectory: sessionDirectory, removeRetainedState: result.isComplete)
            self.activeSession = nil
            self.latestCompletedSession = session
            // The cleanup below covers one that was put off, so the state change does not start a second.
            self.sweepSkippedForStart = false
            self.state = .completed(session.id)
            self.operationGeneration = nil
            MeetingPCMRuntimeDiagnostics.completedDetailed(.resultPublish, since: publishBegan)
            let handbackStarted = ContinuousClock.now
            await self.releaseActivityLease()
            handbackDuration = handbackStarted.duration(to: .now)
            MeetingTimelineTrace.shared?.record("meeting_processing_completed", fields: ["sessionID": session.id.uuidString,
                "isComplete": String(result.isComplete)])
            await MeetingTimelineTrace.shared?.finish()
            diagnosticOutcome = .completed
            diagnosticStage = .completed
            // afterTranscription policy deletes here; sweep failures are logged, never affect this result.
            Task { @MainActor [weak self] in await self?.sweepExpiredAudio() }
            _ = self.generateTitleIfNeeded(for: session)
            #if DEBUG && os(macOS)
            diagnosticsProcessingSucceeded = true
            #endif
            return session
        } catch {
            // A model stopped halfway can report its own error. Making room is never a failed meeting.
            let error: Error = Task.isCancelled && self.waitingProcessing.contains(session.id) ? CancellationError() : error
            MeetingTimelineTrace.shared?.record("meeting_processing_failed", fields: ["sessionID": session.id.uuidString,
                "cancelled": String(error is CancellationError)])
            await MeetingTimelineTrace.shared?.finish()
            if error is CancellationError { diagnosticOutcome = .cancelled }
            guard self.operationGeneration == generation else {
                diagnosticOutcome = .superseded
                throw error
            }
            // Roll back the rejected transcript and its success together. Live inference can
            // replace the pending ID. Once its first write lands, cancellation or a refused
            // follow-up note must still address the ID on disk.
            self.restoreStoredTranscript(&session, from: inputSession)
            session.processingAttempts = inputSession.processingAttempts
            if let savedResultAttemptID, let lastIndex = session.processingAttempts.indices.last {
                session.processingAttempts[lastIndex].id = savedResultAttemptID
            }
            if error is CancellationError {
                if requestedLanguageCode != nil, let lastIndex = session.processingAttempts.indices.last {
                    session.processingAttempts[lastIndex].errorCode = "cancelled"
                    session.processingAttempts[lastIndex].completedAt = Date()
                }
                self.restoreRetainedLanguage(&session, retainedLanguage: retainedLanguage)
                session.state = hadVisibleTranscript ? .completed : .interrupted
                session.updatedAt = Date()
                _ = await self.finishProcessingRollback(session, generation: generation, failure: nil, logging: "processing_cancelled")
                throw error
            }
            let failure = Self.failure(from: error, domain: .processing,
                recoverable: !deferFailedLiveTranscription || session.hasRetryableAudio)
            diagnosticFailureCode = MeetingSessionFailure.diagnosticCode(for: error)
            self.failureReporter(.processing, error)
            self.processingFailuresReported &+= 1
            // A verified but unpublished sidecar stays unreferenced for retry.
            if let lastIndex = session.processingAttempts.indices.last {
                session.processingAttempts[lastIndex].errorCode = failure.code
                session.processingAttempts[lastIndex].completedAt = Date()
            }
            session.failures.append(failure)
            self.restoreRetainedLanguage(&session, retainedLanguage: retainedLanguage)
            session.state = hadVisibleTranscript ? .completed : .failed
            let keepPartial = recoveringCapturedAudio && session.hasRetryableAudio
                && session.transcriptSegments.contains { !$0.isEcho && $0.hasReadableContent }
            if keepPartial { session.state = .interrupted }
            if case MeetingCoordinatorError.retainedTranscriptionDeferred = error {
                session.state = .interrupted
            }
            session.updatedAt = Date()
            session = await self.finishProcessingRollback(
                session,
                generation: generation,
                failure: hadVisibleTranscript || keepPartial ? nil : failure,
                logging: "processing_failed"
            )
            if keepPartial { diagnosticOutcome = .partial; return session }
            throw error
        }
    }

    /// A reopened recording has no capture admission. Its store checks cancellation while
    /// resolving the owner, so join a fresh task for the rollback, including any later edits.
    private func finishProcessingRollback(
        _ input: MeetingSession, generation: UUID, failure: MeetingSessionFailure?, logging context: String
    ) async -> MeetingSession {
        await Task { @MainActor in
            var session = input
            guard self.operationGeneration == generation else { return session }
            await self.savePipelineCopy(&session, logging: context)
            guard self.operationGeneration == generation else { return session }
            self.publishRetryOutcome(session, failure: failure)
            await self.releaseActivityLease()
            return session
        }.value
    }

    private func updateProcessingStage(_ stage: MeetingProcessingStage, generation: UUID) {
        guard self.operationGeneration == generation, var session = self.activeSession else { return }
        session.state = .processing
        if let lastIndex = session.processingAttempts.indices.last {
            session.processingAttempts[lastIndex].stage = stage
        }
        session.updatedAt = Date()
        self.activeSession = session
        self.send(.process(session.id, stage))
        self.enqueuePersistence(session)
    }

    private func handleCaptureEvent(_ event: MeetingCaptureEvent, generation: UUID) {
        guard self.captureGeneration == generation, var session = self.activeSession else { return }
        var requiresPersistence = true
        self.liveTranscriptionCoordinator?.recordComparisonCaptureEvent(event)
        switch event {
        case .sourceApplicationEnded: return // routeCaptureEvent converts it before it gets here.
            #if os(macOS)
            case let .microphoneMuteStateChanged(muteState):
                if self.microphoneMuteState != muteState {
                    self.microphoneMuteState = muteState
                    self.processingLogger("Meeting microphone_mute state=\(muteState.rawValue)")
                }
                if muteState == .manuallyMuted, !self.recordingMute.manualMuteUsed { self.recordingMute.manualMuteUsed = true }
                return // Ephemeral status only; no polling observations are written into meeting history.
            case .callMicrophoneObservationBound:
                if self.recordingMute.observation == .notBound { self.recordingMute.observation = .bound }
                return
            case let .callMicrophoneSynchronizationChanged(confirmed):
                if self.recordingMute.followsCallMicrophone, self.callMicrophoneConfirmed != confirmed {
                    self.callMicrophoneConfirmed = confirmed
                }
                return
            case .callMicrophoneMuteSeen:
                if !self.recordingMute.callMuteSeen { self.recordingMute.callMuteSeen = true }
                return
            #endif
        case let .audioComparisonProbeStarted(probe):
            self.liveTranscriptionCoordinator?.attachComparisonProbe(probe)
            return // Diagnostic-only: no recording, persistence, navigation or transcript writes.
        case let .microphoneEchoProtectionChanged(protection):
            let kind: MeetingInterruptionKind = protection == .unfiltered ? .echoFilteringUnavailable : .echoFilteringRestored
            if session.events.last(where: { $0.kind == .echoFilteringUnavailable || $0.kind == .echoFilteringRestored })?.kind == kind {
                return
            }
            self.processingLogger("Meeting echo_protection state=\(protection.rawValue)")
            session.events.append(MeetingSessionEvent(
                id: UUID(),
                occurredAt: Date(),
                kind: kind,
                trackID: nil,
                detail: protection.transcriptWarning
            ))
        case let .trackHealth(trackID, health):
            if health.status == .healthy {
                self.startupWriterFailures.remove(trackID)
            }
            guard let index = session.audioTracks.firstIndex(where: { $0.id == trackID }) else {
                if session.state == .preparing {
                    self.startupTrackHealth[trackID] = health
                }
                return
            }
            let previousHealth = session.audioTracks[index].health
            let previousState = session.state
            var health = health
            // On iPhone the file writer and the microphone both report this track, and only the writer counts losses.
            health.droppedSampleCount = max(health.droppedSampleCount, previousHealth.droppedSampleCount)
            let kind = session.audioTracks[index].kind
            let microphoneMayBeActive: Bool
            #if os(macOS)
            microphoneMayBeActive = self.microphoneMuteState.admitsMicrophone
            #else
            microphoneMayBeActive = true
            #endif
            let watchdogTripped = microphoneMayBeActive && kind == .applicationAudio && health.status != .degraded
                && (health.silentForSeconds ?? 0) >= Self.silenceWatchdogThresholdSeconds
                && (self.trackHealth[.microphone]?.silentForSeconds).map {
                    $0 < Self.microphoneRecentActivityThresholdSeconds
                } == true
            if kind == .applicationAudio {
                self.silenceWatchdogActive = watchdogTripped
            }
            if watchdogTripped {
                health.status = .degraded
                health.detail = "No meeting audio is being captured while your microphone is active."
            }
            session.audioTracks[index].health = health
            self.trackHealth[kind] = health
            // The writer can still report damage while Stop drains. Keep the health and
            // loss counter without reopening the recording controls.
            if health.status == .degraded, session.state == .recording || session.state == .recordingDegraded {
                session.state = .recordingDegraded
                self.state = .recordingDegraded(session.id)
                if watchdogTripped {
                    self.degradeReason = self.degradeReason ?? .silence
                } else if !self.startupWriterFailures.contains(trackID) {
                    self.degradeReason = .sticky
                }
            } else if session.state == .recordingDegraded,
                      self.degradeReason == .startupWriterFailure,
                      self.startupWriterFailures.isEmpty,
                      !session.audioTracks.contains(where: { $0.health.status == .degraded })
            {
                if self.send(.recover(session.id)) { session.state = .recording }
                self.degradeReason = nil
            } else if kind == .applicationAudio, session.state == .recordingDegraded,
                      self.degradeReason == .silence,
                      (health.silentForSeconds ?? 0) < Self.silenceWatchdogThresholdSeconds,
                      !session.audioTracks.contains(where: { $0.id != trackID && $0.health.status == .degraded })
            {
                if self.send(.recover(session.id)) { session.state = .recording }
                self.degradeReason = nil
            }
            if previousHealth.status != health.status {
                self.processingLogger("Meeting track_health track=\(kind.rawValue) status=\(health.status.rawValue) silenceWatchdog=\(watchdogTripped)")
            }
            // Meter, sample timestamps and silence duration remain current in `trackHealth` and in the meters.
            // Saving the growing transcript for every capture tick can keep flush() waiting
            // indefinitely. Durable capture transitions still save immediately; canonical and
            // chunk saves include health at most five seconds old, the terminal save the final one.
            requiresPersistence = previousHealth.status != health.status
                || previousHealth.detail != health.detail
                || previousHealth.droppedSampleCount != health.droppedSampleCount
                || previousState != session.state
            // Publishing the session recomputes the whole window, so it takes a plain tick every five seconds.
            if !requiresPersistence, let taken = previousHealth.lastSampleAt, let newest = health.lastSampleAt,
               (0..<Self.sessionHealthInterval).contains(newest.timeIntervalSince(taken)) { return }
        case let .chunkFinalized(trackID, chunk, format):
            guard let index = session.audioTracks.firstIndex(where: { $0.id == trackID }) else { return }
            if !session.audioTracks[index].chunks.contains(where: { $0.id == chunk.id }) {
                session.audioTracks[index].chunks.append(chunk)
            }
            session.audioTracks[index].format = format
            if let currentFirstPresentationTime = session.timebase.firstPresentationTime {
                session.timebase.firstPresentationTime = min(currentFirstPresentationTime, chunk.presentationStart)
            } else {
                session.timebase.firstPresentationTime = chunk.presentationStart
            }
        case let .captureMethodChanged(trackID, method, ack):
            // Resumed after this lands, before the upgrade opens the gate. Downgrades pass `ack: nil`.
            defer { ack?.resume() }
            guard let index = session.audioTracks.firstIndex(where: { $0.id == trackID }) else { return }
            session.audioTracks[index].captureMethod = method
            self.processingLogger("Meeting capture_method track=\(session.audioTracks[index].kind.rawValue) method=\(method.rawValue)")
            if session.audioTracks[index].kind == .microphone {
                self.liveTranscriptionCoordinator?.setMicrophoneCaptureMethod(method)
                self.liveTranscriptionCoordinator?.resetMicrophoneUtterance()
            }
            session.events.append(MeetingSessionEvent(
                id: UUID(),
                occurredAt: Date(),
                kind: .microphoneChanged,
                trackID: trackID,
                detail: "Microphone capture switched to \(method.rawValue)."
            ))
            // Only clear degradation this change plausibly caused — never a sticky one.
            if session.state == .recordingDegraded,
               self.degradeReason == nil || self.degradeReason == .sourceLoss || self.degradeReason == .silence,
               !session.audioTracks.contains(where: { $0.health.status == .degraded })
            {
                if self.send(.recover(session.id)) { session.state = .recording }
                self.degradeReason = nil
            }
        case let .liveAudioShed(trackID, detail):
            // Live recognition continues. The session takes the coverage receipt now, and
            // Stop processes the saved audio once when the recording kept it.
            self.liveAudioShedSessionID = session.id
            self.handleCaptureEvent(.interrupted(kind: .transcriptCoverageIncomplete, trackID: trackID, detail: detail),
                                    generation: generation)
            return
        case let .interrupted(kind, trackID, detail):
            if kind == .transcriptCoverageIncomplete {
                if session.events.contains(where: { $0.kind == kind }) { return }
                session.transcriptIsComplete = false
                self.processingLogger("Meeting live transcript coverage incomplete reason=withheld_live_frames track=\(trackID?.uuidString ?? "none")")
            }
            if kind == .liveTranscriptionDeferred {
                if session.events.contains(where: { $0.kind == .liveTranscriptionDeferred }) { return }
                let live = self.liveTranscriptionCoordinator
                self.liveTranscriptionCoordinator = nil
                let pending = self.pendingSpeechCapture
                pending?.stop(); self.pendingSpeechCapture = nil; self.pendingSpeech = .empty
                let publication = self.livePrivacyPublication
                let processing = self.processing, id = session.id
                let delivery = self.retainedPCMDelivery
                self.retainedPCMProjection?.cancel()
                self.schedulePendingSpeechTeardown {
                    await pending?.stopAndWait()
                    await publication.stop()
                    await live?.stop()
                    await processing.cancelMemoryAudio(sessionID: id)
                    await delivery?.finish()
                }
                self.liveTranscript.availability = .unavailable(reason: AppLocalization.text("Audio recording continues. Live transcription will be retried later."))
                self.liveTranscript.partials.removeAll()
                self.liveTranscript.revision += 1
                session.transcriptIsComplete = false
                if delivery == nil { self.memoryCheckpointGeneration = nil }
            }
            let trackKind = trackID.flatMap { id in session.audioTracks.first { $0.id == id }?.kind.rawValue } ?? "none"
            self.processingLogger("Meeting capture_event kind=\(kind.rawValue) track=\(trackKind) state=\(session.state.rawValue)")
            if kind == .metadataPersistenceRecovered {
                if self.degradeReason == .metadata, session.state == .preparing { self.degradeReason = nil }
                if self.degradeReason == .metadata, session.state == .recordingDegraded,
                   !session.audioTracks.contains(where: { $0.health.status == .degraded }) {
                    session.state = .recording; self.state = .recording(session.id); self.degradeReason = nil
                }
                session.updatedAt = Date(); self.activeSession = session
                if session.state != .preparing { self.enqueuePersistence(session) }
                return
            }
            if session.state == .preparing {
                switch kind {
                case .writerFailure:
                    self.startupWriterFailures.insert(trackID)
                    if let trackID {
                        var health = self.startupTrackHealth[trackID] ?? .waiting
                        health.status = .degraded
                        health.detail = detail
                        self.startupTrackHealth[trackID] = health
                    }
                case .metadataPersistenceDelayed:
                    if self.degradeReason == nil { self.degradeReason = .metadata }
                case .sourceLost:
                    self.degradeReason = self.degradeReason ?? .sourceLoss
                case .sourceRecovered:
                    if self.degradeReason == .sourceLoss { self.degradeReason = nil }
                case .voiceProcessingDeclined, .transcriptCoverageIncomplete:
                    break
                default:
                    self.degradeReason = .sticky
                }
            }
            session.events.append(MeetingSessionEvent(
                id: UUID(),
                occurredAt: Date(),
                kind: kind,
                trackID: trackID,
                detail: detail
            ))
            Self.markDiscardedMemoryCaptureIncomplete(&session, event: kind)
            if kind == .captureStoppedUnexpectedly {
                session.state = .interrupted
                self.send(.interrupt(session.id))
                session.updatedAt = Date()
                self.activeSession = session
                self.captureGeneration = nil
                self.degradeReason = nil
                self.operationGeneration = nil
                self.enqueuePersistence(session)
                self.beginUnexpectedStop(sessionID: session.id, generation: generation)
                return
            } else if kind == .sourceRecovered, session.state == .recordingDegraded,
                      self.degradeReason == .sourceLoss
            {
                if !self.startupWriterFailures.isEmpty {
                    self.degradeReason = .startupWriterFailure
                } else if !session.audioTracks.contains(where: { $0.health.status == .degraded }) {
                    if self.send(.recover(session.id)) { session.state = .recording }
                    self.degradeReason = nil
                } else if self.silenceWatchdogActive,
                          !session.audioTracks.contains(where: { $0.kind != .applicationAudio && $0.health.status == .degraded })
                {
                    self.degradeReason = .silence
                }
            } else if kind != .sourceRecovered, kind != .voiceProcessingDeclined, kind != .transcriptCoverageIncomplete,
                      session.state == .recording || session.state == .recordingDegraded
            {
                if self.send(.degrade(session.id)) { session.state = .recordingDegraded }
                if kind == .sourceLost, self.degradeReason != .sticky {
                    self.degradeReason = .sourceLoss
                } else if kind == .metadataPersistenceDelayed, self.degradeReason == nil || self.degradeReason == .metadata {
                    self.degradeReason = .metadata
                } else {
                    self.degradeReason = .sticky
                }
            }
        }
        session.updatedAt = Date()
        self.activeSession = session
        // startRecording persists the settled tracks and any startup events together. Queuing
        // a preparing snapshot here could overwrite that newer state after start returns.
        if requiresPersistence, session.state != .preparing {
            self.enqueuePersistence(session)
        }
    }

    private func beginUnexpectedStop(sessionID: MeetingSessionID, generation: UUID) {
        guard self.interruptionTask == nil, self.terminationTask == nil else { return }
        if self.captureStopHandoff?.sessionID != sessionID || self.captureStopHandoff?.generation != generation {
            self.captureStopHandoff = (sessionID, generation, nil, nil)
        }
        self.interruptionTask = Task { @MainActor [weak self] in
            await self?.finishUnexpectedStop(sessionID: sessionID, generation: generation)
        }
    }

    /// Pichi: joins what still goes on with a recording whose capture broke off: its last words, then the
    /// pass over its saved sound that iPhone and iPad begin by themselves.
    func joinInterruptedRecording(_ sessionID: MeetingSessionID) async {
        await self.interruptionTask?.value
        if let pass = self.passAfterUnexpectedStop, pass.sessionID == sessionID { await pass.task.value }
    }

    /// Pichi: joins the transcription of a meeting that made room for a live recording. It goes on by itself once
    /// the microphone is free; when that fails, the meeting keeps its Retry and nothing is waited for any more.
    func joinWaitingProcessing(_ sessionID: MeetingSessionID) async {
        while !Task.isCancelled {
            if self.waitingProcessing.contains(sessionID) {
                _ = await self.$waitingProcessing.values.first { !$0.contains(sessionID) }
            } else if self.retrySessionID == sessionID, let retryTask = self.retryTask {
                _ = await retryTask.result
                // Whoever began it clears it next.
                await Task.yield()
            } else { return }
        }
    }

    private func finishUnexpectedStop(sessionID: MeetingSessionID, generation: UUID) async {
        guard var session = self.activeSession, session.id == sessionID else {
            self.interruptionTask = nil
            return
        }
        do {
            let stopResult = try await self.capture.stop(sessionID: sessionID)
            self.preserveCaptureStopHandoff(stopResult, sessionID: sessionID, generation: generation)
            Self.apply(stopResult, to: &session)
        } catch {
            self.logFailure(.unexpectedStop, error, " session=\(sessionID)")
            if let partialResult = Self.partialStopResult(from: error) {
                self.preserveCaptureStopHandoff(partialResult, sessionID: sessionID, generation: generation,
                    failure: Self.failure(from: error, domain: .capture, recoverable: true))
                Self.apply(partialResult, to: &session)
            } else {
                await self.capture.shutdownForTermination()
                session.endedAt = session.endedAt ?? Date()
            }
            session.failures.append(Self.failure(from: error, domain: .capture, recoverable: true))
        }
        self.reportRecordingFinished(session, stop: .unexpected)
        await self.finishMemoryCheckpointDrain(sessionID: session.id)
        self.mergeLatestMemoryCheckpoint(into: &session)
        await self.tearDownLiveTranscription()
        guard self.terminationTask == nil, !Task.isCancelled else { return }

        session.state = .interrupted
        if Self.shouldQueuePendingAttempt(for: session) {
            session.processingAttempts.append(Self.pendingProcessingAttempt())
        }
        session.updatedAt = Date()
        await self.flushQueuedPersistence()
        await self.save(session, logging: "unexpected_stop")
        self.activeSession = session
        self.trackHealth = Dictionary(uniqueKeysWithValues: session.audioTracks.map { ($0.kind, $0.health) })
        self.send(.interrupt(session.id))
        await self.releaseActivityLease()
        MeetingTimelineTrace.shared?.record("meeting_capture_interrupted", fields: ["sessionID": session.id.uuidString])
        await MeetingTimelineTrace.shared?.finish()
        self.interruptionTask = nil
        if self.transcribesAfterUnexpectedStop, session.hasRetryableAudio {
            // A failure stays on the session and keeps the Retry button.
            self.passAfterUnexpectedStop = (session.id, Task { [weak self] in
                _ = try? await self?.retryProcessing(sessionID: session.id)
                self?.passAfterUnexpectedStop = nil
            })
        } else {
            self.continueWaitingProcessing()
        }
    }

    private func handleStopFailure(
        _ error: Error,
        session inputSession: MeetingSession,
        generation: UUID
    ) async {
        guard self.operationGeneration == generation else { return }
        var session = inputSession
        self.mergeLatestMemoryCheckpoint(into: &session)
        self.captureGeneration = nil
        self.degradeReason = nil
        self.operationGeneration = nil
        if let partialResult = Self.partialStopResult(from: error) {
            Self.apply(partialResult, to: &session)
        } else {
            await self.capture.shutdownForTermination()
            session.endedAt = session.endedAt ?? Date()
        }
        self.reportRecordingFinished(session, stop: .stopFailed)
        await self.finishMemoryCheckpointDrain(sessionID: session.id)
        self.mergeLatestMemoryCheckpoint(into: &session)
        await self.tearDownLiveTranscription()
        let failure = Self.failure(from: error, domain: .capture, recoverable: true)
        session.failures.append(failure)
        session.events.append(MeetingSessionEvent(
            id: UUID(),
            occurredAt: Date(),
            kind: .captureStoppedUnexpectedly,
            trackID: nil,
            detail: error.localizedDescription
        ))
        session.state = .interrupted
        if Self.shouldQueuePendingAttempt(for: session) {
            session.processingAttempts.append(Self.pendingProcessingAttempt())
        }
        session.updatedAt = Date()
        await self.flushQueuedPersistence()
        await self.savePipelineCopy(&session, logging: "stop_failure")
        self.activeSession = session
        self.trackHealth = Dictionary(uniqueKeysWithValues: session.audioTracks.map { ($0.kind, $0.health) })
        self.send(.interrupt(session.id))
        await self.releaseActivityLease()
        MeetingTimelineTrace.shared?.record("meeting_stop_failed", fields: ["sessionID": session.id.uuidString])
        await MeetingTimelineTrace.shared?.finish()
    }

    private func reportRecordingFinished(_ session: MeetingSession, stop: MeetingRecordingStopKind) {
        self.activityReporter(.recordingFinished(MeetingRecordingFacts(session), stop: stop, mute: self.recordingMute))
    }

    func noteCommunicationModule(_ moduleID: String, for sessionID: MeetingSessionID) {
        guard self.isRecording, var current = self.activeSession, current.id == sessionID,
              current.communicationModuleID != moduleID else { return }
        current.communicationModuleID = moduleID
        current.updatedAt = Date()
        self.activeSession = current
        self.enqueuePersistence(current)
    }

    private func enqueuePersistence(_ session: MeetingSession) {
        self.persistence.enqueue(session)
    }

    private func logFailure(
        _ operation: MeetingFailureOperation, _ error: Error, _ fields: String = "", logs: Bool = true, reports: Bool = true
    ) {
        guard !(error is CancellationError) else { return }
        if logs {
            self.processingLogger("Meeting \(operation.rawValue) outcome=failed\(fields) errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))")
        }
        if reports { self.failureReporter(operation, error) }
    }

    @discardableResult
    private func save(_ session: MeetingSession, logging context: String) async -> Bool {
        do {
            try await self.store.save(session)
            return true
        } catch {
            self.logFailure(.save, error, " context=\(context) session=\(session.id)")
            return false
        }
    }

    private func flushQueuedPersistence() async {
        await self.persistence.flush()
    }

    private func schedulePendingSpeechTeardown(_ operation: @escaping @MainActor () async -> Void) {
        let previous = self.pendingSpeechTeardownTask?.task
        self.pendingSpeechTeardownTask = (UUID(), Task {
            await previous?.value
            await operation()
        })
    }

    private func joinPendingSpeechTeardown() async {
        while let current = self.pendingSpeechTeardownTask {
            await current.task.value
            if self.pendingSpeechTeardownTask?.id == current.id {
                self.pendingSpeechTeardownTask = nil
            }
        }
    }

    /// Must complete before any code path that calls into `processing.process`, so both live
    /// engines' CoreML models are released before the batch pipeline's `ensureAsrReady()` loads.
    private func tearDownLiveTranscription() async {
        self.locationTask?.cancel()
        await self.locationTask?.value
        self.locationTask = nil
        if let pending = self.liveTranscriptionTeardownTask {
            await pending.value
            return
        }
        // Close callback admission before suspension. A queued update must not
        // start new privacy work while the canceled worker is being joined.
        let coordinator = self.liveTranscriptionCoordinator
        self.liveTranscriptionCoordinator = nil
        self.logPendingSpeechState("capture_teardown")
        let pendingCapture = self.pendingSpeechCapture
        pendingCapture?.stop()
        self.pendingSpeechCapture = nil
        self.pendingSpeech = .empty
        self.pendingSpeechDiagnosticID = nil
        let publication = self.livePrivacyPublication
        let cleanup = Task { @MainActor in
            await self.joinPendingSpeechTeardown()
            await pendingCapture?.stopAndWait()
            await publication.stop()
            await coordinator?.stop()
        }
        self.liveTranscriptionTeardownTask = cleanup
        await cleanup.value
        self.liveTranscriptionTeardownTask = nil
        #if os(macOS)
        if case let .stopping(id) = self.state, self.activeSession?.id == id,
           self.activeSession?.isLocalContentConcealed == false {
            self.finalLiveTranscript.send((id, self.liveTranscript))
        }
        #endif
        self.liveTranscript = .empty
    }

    /// Optional metadata uses the existing authoritative snapshot and save queue. It never
    /// owns audio, blocks admission, changes a custom title or publishes after Stop.
    private func beginLocationCapture(for session: MeetingSession, generation: UUID, mayAskForAccess: Bool) {
        guard session.mode == .inRoom, session.locationName == nil, self.settings.meetingLocationEnabled,
              let resolver = self.locationResolver, mayAskForAccess || resolver.hasLocationAccess else { return }
        // Session creation precedes native/model startup and can be much earlier than
        // actual capture. Freshness is measured from this newly admitted location request.
        let requestedAt = Date()
        let selected = AppLocalization.language
        let languages = [selected] + PichiInterfaceLanguage.allCases.filter { $0 != selected }
        let previous = self.locationTask
        previous?.cancel()
        self.locationTask = Task { @MainActor [weak self] in
            await previous?.value
            guard !Task.isCancelled, self?.settings.meetingLocationEnabled == true else { return }
            let location = await resolver.locate(startedAt: requestedAt, languages: languages) { [weak self] found in
                self?.keepLocation(found, sessionID: session.id, generation: generation)
            }
            if let location { self?.keepLocation(location, sessionID: session.id, generation: generation) }
        }
    }

    /// The position is saved as soon as it is known, so a Stop that comes while its address is
    /// awaited waits for nothing and keeps it. A Stop cancels the lookup before it takes its
    /// snapshot; nothing is published after that.
    private func keepLocation(_ location: MeetingLocation, sessionID: MeetingSessionID, generation: UUID) {
        guard self.locationTask?.isCancelled == false, self.captureGeneration == generation, self.isRecording,
              self.settings.meetingLocationEnabled, var current = self.activeSession, current.id == sessionID,
              current.location != location else { return }
        current.location = location
        current.updatedAt = Date()
        self.activeSession = current
        self.enqueuePersistence(current)
    }

    /// Pichi: an address is asked for only while the person wants places, the system allows them and no capture is near.
    private var mayLookUpAddresses: Bool {
        self.settings.meetingLocationEnabled && self.locationResolver?.hasLocationAccess == true
            && !self.isRecording && !self.hasPendingStart && self.terminationTask == nil
    }

    /// Pichi: compressing sound gives way to every recording and transcription.
    private var mayCompactAudio: Bool {
        !self.isRecording && !self.isProcessing && !self.hasPendingStart && !self.hasBlockingActivityTask
            && !self.isDeleting && self.terminationTask == nil
    }

    /// Pichi: only the places of the sound have changed.
    private func refreshAudio(with saved: MeetingSession) {
        if self.activeSession?.id == saved.id { self.activeSession?.audioTracks = saved.audioTracks }
        if self.latestCompletedSession?.id == saved.id { self.latestCompletedSession?.audioTracks = saved.audioTracks }
    }

    /// Pichi: writes an address found later and nothing else. It takes no mutation gate, which
    /// would make a start fail; the store does the change in one step. A recording that something
    /// else is working on waits for the next look.
    private func addFoundAddress(_ address: String, language: PichiInterfaceLanguage, to id: MeetingSessionID,
                                 expectedOwnership: MeetingProfileOwnership?) async {
        await self.flushQueuedPersistence()
        guard self.mayLookUpAddresses, !self.isMutatingSession, !self.isDeleting, !self.isHeldByCaptureOrProcessing(id),
              let saved = try? await self.store.addLocationAddress(address, language: language, to: id,
                                                                   expectedOwnership: expectedOwnership) else { return }
        if self.activeSession?.id == id { self.activeSession?.location = saved.location }
        if self.latestCompletedSession?.id == id { self.latestCompletedSession?.location = saved.location }
        // The one refresh signal of saved history.
        self.retentionSweepRevision &+= 1
    }

    private func releaseActivityLease() async {
        guard let lease = self.activityLease else { return }
        #if DEBUG && os(macOS)
        AudioTopologyDiagnostics.record(.phaseBegin, owner: .meetingCoordinator, queueRole: .mainControl, phase: .activityLease)
        defer { AudioTopologyDiagnostics.record(.phaseEnd, owner: .meetingCoordinator, queueRole: .mainControl, phase: .activityLease) }
        #endif
        self.isHandingBackAudio = true
        defer { self.isHandingBackAudio = false }
        await self.audioArbiter.release(lease)
        self.activityLease = nil
    }

    /// Only called after the completed session save succeeds; on failure the checkpoint stays so a
    /// retry can resume from it.
    private func removeCheckpoint(sessionDirectory: URL, removeRetainedState: Bool) {
        do { if removeRetainedState { try MeetingRetainedProcessingCheckpoint.remove(in: sessionDirectory) } }
        catch {
            DebugLogger.shared.warning("Failed to remove retained meeting processing state after completion.",
                                       source: "MeetingSessionCoordinator")
        }
        let url = sessionDirectory.appendingPathComponent("checkpoint.json", isDirectory: false)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            DebugLogger.shared.warning(
                "Failed to remove meeting checkpoint after completion: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))",
                source: "MeetingSessionCoordinator"
            )
        }
    }

    private static func makeTimebase(recordingTimePolicy: MeetingRecordingTimePolicy?) -> MeetingTimebaseMetadata {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return MeetingTimebaseMetadata(
            startedHostTime: mach_absolute_time(),
            machTimebaseNumerator: info.numer,
            machTimebaseDenominator: info.denom,
            firstPresentationTime: nil,
            recordingTimePolicy: recordingTimePolicy
        )
    }

    private static func pendingProcessingAttempt() -> MeetingProcessingAttempt {
        MeetingProcessingAttempt(
            id: UUID(),
            startedAt: Date(),
            completedAt: nil,
            stage: .pending,
            pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
            asrProvider: nil,
            asrModel: nil,
            diarizationModel: nil,
            lastCompletedTrackID: nil,
            errorCode: nil
        )
    }

    /// A rejected PCM block has no replay source in strict memory-only capture. A final
    /// accepted batch can be complete locally while this captured session still has a hole.
    private static func markDiscardedMemoryCaptureIncomplete(
        _ session: inout MeetingSession, event: MeetingInterruptionKind
    ) {
        guard event == .writerBackpressure, session.audioStorageMode == .memoryOnly else { return }
        session.transcriptIsComplete = false
    }

    private func preserveCaptureStopHandoff(
        _ result: MeetingCaptureStopResult, sessionID: MeetingSessionID, generation: UUID,
        failure: MeetingSessionFailure? = nil
    ) {
        guard self.activeSession?.id == sessionID, let owner = self.captureStopHandoff,
              owner.sessionID == sessionID, owner.generation == generation else { return }
        var receipt = result
        receipt.nameCallSpeakers = nil
        self.captureStopHandoff = (sessionID, generation, receipt, owner.failure ?? failure)
    }

    private func takeCaptureStopHandoff(sessionID: MeetingSessionID, generation: UUID?)
        -> (result: MeetingCaptureStopResult, failure: MeetingSessionFailure?)? {
        guard self.activeSession?.id == sessionID, let owner = self.captureStopHandoff,
              owner.sessionID == sessionID, owner.generation == generation,
              let result = owner.result else { return nil }
        self.captureStopHandoff = nil
        return (result, owner.failure)
    }

    private static func apply(_ stopResult: MeetingCaptureStopResult, to session: inout MeetingSession) {
        let previousTracks = session.audioTracks
        session.audioTracks = stopResult.tracks
        // The writer's loss count can be newer than the microphone's stop receipt.
        for index in session.audioTracks.indices {
            let track = session.audioTracks[index]
            if let prior = previousTracks.first(where: { $0.id == track.id }),
               prior.health.droppedSampleCount > track.health.droppedSampleCount {
                session.audioTracks[index].health.droppedSampleCount = prior.health.droppedSampleCount
            }
        }
        session.endedAt = stopResult.stoppedAt
        if stopResult.liveCoverageIncomplete { session.transcriptIsComplete = false }
        if stopResult.transcriptionDeferred {
            session.transcriptIsComplete = false
            if !session.events.contains(where: { $0.kind == .liveTranscriptionDeferred }) {
                session.events.append(.init(id: UUID(), occurredAt: stopResult.stoppedAt, kind: .liveTranscriptionDeferred,
                    trackID: nil, detail: AppLocalization.text("Transcription can be retried from the saved audio.")))
            }
        }
        if session.timebase.recordingTimePolicy == .hostMonotonicV1 {
            session.timebase.endedHostTime = stopResult.stoppedHostTime ?? mach_absolute_time()
        }
        session.timebase.firstPresentationTime = self.firstPresentationTime(in: stopResult.tracks)
    }

    private static func partialStopResult(from error: Error) -> MeetingCaptureStopResult? {
        guard let captureError = error as? MeetingCaptureError else { return nil }
        switch captureError {
        case let .captureStopFailed(_, partialResult):
            return partialResult
        default:
            return nil
        }
    }

    private static func shouldQueuePendingAttempt(for session: MeetingSession) -> Bool {
        session.hasFinalizedAudio
            && !session.processingAttempts.contains(where: { $0.completedAt == nil })
    }

    private static func nonViableRecoveryFailure(for session: MeetingSession) -> MeetingSessionFailure {
        let hasAudio = session.hasFinalizedAudio
        let message: String
        if session.audioTracks.isEmpty {
            message = "Recording never started — no audio was captured."
        } else if hasAudio {
            message = "Some tracks are missing, but captured audio was preserved."
        } else {
            message = "No finalized audio survived."
        }
        return Self.failure(
            from: MeetingCoordinatorError.noRecoverableAudio,
            domain: .persistence,
            recoverable: hasAudio,
            message: message
        )
    }

    private static func markRecoverableInterrupted(_ inputSession: MeetingSession) -> MeetingSession {
        var session = inputSession
        let previousState = session.state
        // Stop had been pressed, so only what follows a recording was cut off.
        let hadStopped = previousState == .stopping || previousState == .processing
        session.state = .interrupted
        if session.endedAt == nil {
            session.endedAt = session.audioTracks
                .compactMap(\.health.lastSampleAt)
                .max() ?? session.updatedAt
        }
        if previousState != .interrupted {
            session.events.append(MeetingSessionEvent(
                id: UUID(),
                occurredAt: Date(),
                kind: hadStopped ? .appTermination : .captureStoppedUnexpectedly,
                trackID: nil,
                detail: hadStopped
                    ? AppBrand.text("FluidVoice restarted before transcription completed.")
                    : AppBrand.text("FluidVoice restarted before capture finalized.")
            ))
        }
        if Self.shouldQueuePendingAttempt(for: session) {
            session.processingAttempts.append(Self.pendingProcessingAttempt())
        }
        session.updatedAt = Date()
        return session
    }

    private static func hasRecoverableAudio(_ session: MeetingSession) -> Bool {
        session.endedAt != nil && session.hasFinalizedAudio
    }

    private static func firstPresentationTime(in tracks: [MeetingAudioTrack]) -> MeetingMediaTime? {
        tracks.flatMap(\.chunks).map(\.presentationStart).min()
    }

    private static func failure(
        from error: Error,
        domain: MeetingFailureDomain,
        recoverable: Bool,
        message: String? = nil
    ) -> MeetingSessionFailure {
        MeetingSessionFailure(
            id: UUID(),
            occurredAt: Date(),
            domain: domain,
            code: MeetingSessionFailure.code(for: error),
            message: message ?? error.localizedDescription,
            recoverable: recoverable
        )
    }
}

// MARK: - Notes

extension MeetingSessionCoordinator {
    /// Skips the mutation gate while capture or processing owns the session, so autosave doesn't wait behind
    /// other edits. Callers retry on activityInProgress.
    /// Pichi: like the other edits, notes typed for a meeting shown in one profile never reach another
    /// profile's meeting with the same ID (`expectedOwnership`).
    @discardableResult
    func updateNotes(sessionID: MeetingSessionID, to text: String, expectedOwnership: MeetingProfileOwnership? = nil) async throws -> MeetingSession {
        let notes = MeetingSession.normalizedNotes(text)
        // A passive recovery offer has no in-flight save to carry the notes, so it takes the gated path.
        if var session = self.activeSession, session.id == sessionID,
           self.captureGeneration != nil || self.operationGeneration != nil
        {
            try Self.validateCorrectionOwnership(session, expected: expectedOwnership)
            guard session.notes != notes else { return session }
            session.notes = notes
            session.updatedAt = Date()
            self.activeSession = session
            // While starting, the start's own save carries these notes (carryLiveNotes).
            if self.isRecording { self.enqueuePersistence(session) } else { self.persistPipelineEdit(session) }
            return session
        }
        guard !self.isMutatingSession else { throw MeetingCoordinatorError.activityInProgress }
        self.isMutatingSession = true
        defer { self.releaseMutationGate() }

        await self.ensureRestored()
        await self.flushQueuedPersistence()
        var target = try await self.resolveSession(sessionID)
        try self.assertSafeToMutate(sessionID: sessionID)
        try Self.validateCorrectionOwnership(target, expected: expectedOwnership)
        guard target.notes != notes else { return target }
        target.notes = notes
        target.updatedAt = Date()
        try await self.store.save(target)
        self.refreshSlots(with: target)
        self.send(.edit(sessionID))
        return target
    }

    /// Start, stop and processing finish from an earlier snapshot; notes typed meanwhile live only on activeSession.
    private func carryLiveNotes(into session: inout MeetingSession) {
        guard let live = self.activeSession, live.id == session.id else { return }
        session.notes = live.notes
    }

    /// Re-saves until no edit landed during the await, so the stored copy ends with the latest notes.
    private func saveCarryingLiveNotes(_ session: inout MeetingSession) async throws {
        repeat {
            self.carryLiveNotes(into: &session)
            try await self.store.save(session)
        } while self.hasNewerLiveNotes(than: session)
    }

    /// The live-notes save, with a failure logged and reported instead of thrown.
    @discardableResult
    private func saveCarryingLiveNotes(_ session: inout MeetingSession, logging context: String) async -> Bool {
        do {
            try await self.saveCarryingLiveNotes(&session)
            return true
        } catch {
            self.logFailure(.save, error, " context=\(context) session=\(session.id)")
            return false
        }
    }

    private func hasNewerLiveNotes(than session: MeetingSession) -> Bool {
        self.activeSession?.id == session.id && self.activeSession?.notes != session.notes
    }
}

enum MeetingCoordinatorError: LocalizedError {
    case featureDisabled
    case recordingAlreadyActive
    case noActiveMeeting
    case noRecoverableAudio
    case activityInProgress
    case dictationActive
    case noCorrectionToUndo
    case maintenanceInProgress
    case unsupportedRetranscriptionLanguage
    case retainedTranscriptionDeferred
    case summaryInProgress

    var errorDescription: String? {
        switch self {
        case .featureDisabled:
            return AppBrand.text("Enable FluidMeet in Settings to record a meeting.")
        case .recordingAlreadyActive:
            return AppLocalization.text("Another meeting recording is already active.")
        case .noActiveMeeting:
            return AppLocalization.text("There is no active meeting.")
        case .noRecoverableAudio:
            return AppLocalization.text("This meeting has no finalized audio to retry.")
        case .activityInProgress:
            return AppLocalization.text("Stop the active meeting activity first.")
        case .dictationActive:
            return AppLocalization.text("Stop dictation before starting a meeting recording.")
        case .noCorrectionToUndo:
            return AppLocalization.text("There is nothing to undo.")
        case .maintenanceInProgress:
            return AppBrand.text("FluidVoice is tidying up meeting storage. Try again in a moment.")
        case .unsupportedRetranscriptionLanguage:
            return String(localized: "Choose a language the meeting transcription model supports.")
        case .retainedTranscriptionDeferred:
            return AppLocalization.text("Transcription was interrupted. Captured audio is ready to retry.")
        case .summaryInProgress:
            return AppLocalization.text("Wait for the meeting summary to finish, then try again.")
        }
    }
}

extension MeetingSessionCoordinator {
    /// Change only title metadata before suspending, so every subsequent capture/stop snapshot keeps it.
    /// The serialized persistence queue prevents a slow rename save from overwriting newer audio or state.
    private func renameRecordingSession(sessionID: MeetingSessionID, to title: String, expectedOwnership: MeetingProfileOwnership?) async throws -> MeetingSession {
        guard !self.isMutatingSession, !self.hasBlockingActivityTask, !self.isDeleting,
              var session = self.activeSession, session.id == sessionID, self.isRecording
        else { throw MeetingCoordinatorError.activityInProgress }
        try Self.validateCorrectionOwnership(session, expected: expectedOwnership)
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw MeetingDomainError.emptyMeetingTitle }
        // The shown default name submitted as is changes nothing. Any other name, even the current
        // one, saves again so a rename whose save failed can be retried.
        if session.defaultTitleBase != nil, trimmed == session.displayTitle { return session }
        self.isMutatingSession = true
        defer { self.releaseMutationGate() }
        session.title = trimmed
        session.defaultTitleBase = nil
        session.automaticTitle = nil
        session.updatedAt = Date()
        self.activeSession = session
        do {
            try await self.persistence.save(session)
        } catch {
            // Keep the edited title in the live snapshot so capture updates and stopping can retry it.
            throw NSError(domain: "MeetingTitle", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The title could not be saved yet. Recording can continue; try renaming again to retry.",
                NSUnderlyingErrorKey: error,
            ])
        }
        // Capture or Stop may have advanced the session while its title was being saved.
        if let current = self.activeSession, current.id == sessionID { return current }
        if let completed = self.latestCompletedSession, completed.id == sessionID { return completed }
        return session
    }

    /// Stop and a retry own their meeting from admission until their handback returns.
    func isPipelineSession(_ sessionID: MeetingSessionID) -> Bool {
        (self.stopTask != nil && self.stopSessionID == sessionID)
            || (self.retryTask != nil && self.retrySessionID == sessionID)
    }

    /// The edit is recorded before any await, so a pipeline finishing meanwhile still carries or
    /// saves it, and it shows at once in the copy the page reads. It is also written at once, so
    /// a crash in a long stage does not lose it.
    private func renamePipelineSession(sessionID: MeetingSessionID, to title: String, replacing expected: String? = nil,
                                       expectedOwnership: MeetingProfileOwnership?) async throws -> MeetingSession {
        guard self.interruptionTask == nil, self.terminationTask == nil else { throw MeetingCoordinatorError.activityInProgress }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw MeetingDomainError.emptyMeetingTitle }
        var session: MeetingSession
        if let active = self.activeSession, active.id == sessionID {
            session = active
        } else if let completed = self.latestCompletedSession, completed.id == sessionID {
            session = completed
        } else {
            session = try await self.resolveSession(sessionID)
            // Admission may have finished during the read; route the edit by the current owner.
            guard self.isPipelineSession(sessionID) else {
                return try await self.renameSession(sessionID: sessionID, to: title, replacing: expected, expectedOwnership: expectedOwnership)
            }
        }
        try Self.validateCorrectionOwnership(session, expected: expectedOwnership)
        // A copy read from disk may not have the last typed name yet.
        self.applyPipelineTitleEdit(to: &session)
        if let expected, session.title != expected { return session }
        // As during the recording: the default name submitted as it is shown stays a default one.
        if session.defaultTitleBase != nil, trimmed == session.displayTitle { return session }
        self.pipelineTitleEdit = (sessionID, trimmed, false)
        self.applyPipelineTitleEdit(to: &session)
        self.refreshSlots(with: session)
        self.persistPipelineEdit(session)
        return session
    }

    /// Queues the live copy of a stopping or processing meeting. The pipeline drains this queue before
    /// each of its own writes, and nothing is queued during one, so its newer transcript always lands last.
    private func persistPipelineEdit(_ session: MeetingSession) {
        guard !self.isWritingPipelineCopy, self.isPipelineSession(session.id) else { return }
        self.enqueuePersistence(session)
    }

    /// Renaming never waits for capture, transcription or model handback. Only deletion, a
    /// starting recording, interruption and termination briefly hold every meeting's metadata.
    func canRenameSession(_ sessionID: MeetingSessionID) -> Bool {
        if self.isPipelineSession(sessionID) { return self.interruptionTask == nil && self.terminationTask == nil }
        if self.activeSession?.id == sessionID, self.isRecording {
            return !self.isMutatingSession && !self.hasBlockingActivityTask && !self.isDeleting
        }
        return self.canMutateSession(sessionID)
    }

    /// Edits, undo and deletion of one meeting wait only for work on that meeting.
    /// Pichi: an edit that takes its turn after the ones being saved does not wait for them here.
    func canMutateSession(_ sessionID: MeetingSessionID, afterOtherEdits: Bool = false) -> Bool {
        (afterOtherEdits || !self.isMutatingSession) && (try? self.assertSafeToMutate(sessionID: sessionID)) != nil
    }

    /// Pichi: what is on screen already is stored after whatever is being stored now, instead of failing.
    func waitForOtherEdits() async {
        while self.isMutatingSession {
            await withCheckedContinuation { self.mutationGateWaiters.append($0) }
        }
    }

    /// Transcript text and speaker names, unlike the title and notes, also wait for a queued transcription.
    func canCorrectTranscript(_ sessionID: MeetingSessionID) -> Bool {
        self.canMutateSession(sessionID) && !self.waitingProcessing.contains(sessionID)
    }

    @discardableResult
    private func applyPipelineTitleEdit(to session: inout MeetingSession) -> Bool {
        guard let edit = self.pipelineTitleEdit, edit.sessionID == session.id,
              session.title != edit.title || session.defaultTitleBase != nil || session.automaticTitle != nil || session.generatedTitle != nil
        else { return false }
        session.title = edit.title
        session.defaultTitleBase = nil
        session.automaticTitle = nil
        session.generatedTitle = nil
        session.updatedAt = Date()
        return true
    }

    /// The pipeline save, with a failure logged and reported instead of thrown.
    @discardableResult
    private func savePipelineCopy(_ session: inout MeetingSession, logging context: String) async -> Bool {
        do {
            try await self.savePipelineCopy(&session)
            return true
        } catch {
            self.logFailure(.save, error, " context=\(context) session=\(session.id)")
            return false
        }
    }

    /// Writes the pipeline's own copy. A title set during the write is written right after it,
    /// so neither the rename nor this copy's newer transcript can be lost.
    /// It also carries notes typed meanwhile on the active slot, like `saveCarryingLiveNotes`.
    private func savePipelineCopy(_ session: inout MeetingSession, onFirstSave: (() -> Void)? = nil) async throws {
        self.isWritingPipelineCopy = true
        defer { self.isWritingPipelineCopy = false }
        await self.flushQueuedPersistence()
        self.applyPipelineTitleEdit(to: &session)
        self.carryLiveNotes(into: &session)
        do {
            try await self.store.save(session)
        } catch {
            // An attributes or index error can follow the atomic manifest replacement.
            // Keep the error, but address the rollback to the exact result that landed.
            if let onFirstSave, session.processingAttempts.last?.id != self.activeSession?.processingAttempts.last?.id,
               await self.resultWasWritten(session) {
                onFirstSave()
            }
            throw error
        }
        onFirstSave?()
        self.markPipelineTitleSaved(in: session)
        while true {
            let hasNewerNotes = self.hasNewerLiveNotes(than: session)
            guard self.applyPipelineTitleEdit(to: &session) || hasNewerNotes else { return }
            self.carryLiveNotes(into: &session)
            do {
                try await self.store.save(session)
            } catch where !hasNewerNotes {
                // This copy is already on disk without the title, so the pipeline must not fail over
                // it. The unsaved edit is written again once the pipeline releases the meeting.
                // Notes have no such later write, so their failure still reaches the pipeline.
                self.logFailure(.save, error, " context=title_during_processing session=\(session.id)")
                return
            }
            self.markPipelineTitleSaved(in: session)
        }
    }

    private func resultWasWritten(_ result: MeetingSession) async -> Bool {
        // A cancelled pipeline still needs this owner-checked manifest read. Never reopen audio.
        let saved = await Task { try? await self.store.loadTranscript(id: result.id) }.value
        guard let saved, saved.id == result.id, saved.state == .completed, saved.updatedAt == result.updatedAt,
              (result.profileOwnership ?? .guest).matchesPersistedOwner(saved.profileOwnership) else { return false }
        return saved.processingAttempts == result.processingAttempts && saved.resultSidecarReference == result.resultSidecarReference
    }

    private func markPipelineTitleSaved(in session: MeetingSession) {
        guard let edit = self.pipelineTitleEdit, edit.sessionID == session.id, edit.title == session.title else { return }
        self.pipelineTitleEdit?.isSaved = true
    }

    /// Saves a title that no pipeline write carried, once the pipeline released the meeting.
    /// While termination or an interruption owns every meeting, the active slot already carries
    /// the title and their own save of that slot persists it.
    private func finishPipelineTitleEdit(afterJoiningPipeline: Bool = false) async -> MeetingSession? {
        guard let edit = self.pipelineTitleEdit,
              afterJoiningPipeline || !self.isPipelineSession(edit.sessionID) else { return nil }
        self.pipelineTitleEdit = nil
        guard !edit.isSaved else { return nil }
        if let active = self.activeSession, active.id == edit.sessionID, self.ownsEverySession { return active }
        // Termination waits for the gate itself, with a bound; a pipeline caller waits its turn.
        while !afterJoiningPipeline, self.isMutatingSession {
            await withCheckedContinuation { self.mutationGateWaiters.append($0) }
        }
        do {
            return try await self.renameSavedSession(sessionID: edit.sessionID, to: edit.title,
                                                     expectedOwnership: nil, releasingPipelineEdit: true)
        } catch {
            self.refusedPipelineTitleID = edit.sessionID
            self.logFailure(.save, error, " context=title_after_processing session=\(edit.sessionID)")
            return nil
        }
    }

    /// Whether Start would work now: nothing is running, or what runs can make room.
    var canStartNewRecording: Bool {
        self.isQuiescent || (!self.isYieldingProcessing && (self.isFinishingHandback || self.yieldableSessionID != nil))
    }

    /// The result is saved and shown; only the audio devices and dictation models are being returned.
    private var isFinishingHandback: Bool {
        self.isHandingBackAudio && self.operationGeneration == nil && !self.ownsEverySession && !self.isDeleting
            && (self.stopTask != nil || self.retryTask != nil)
    }

    /// Processing can make room only when everything it needs to continue is on disk.
    private var yieldableSessionID: MeetingSessionID? {
        guard !self.ownsEverySession, !self.isDeleting,
              case let .processing(id, _) = self.state, let session = self.activeSession, session.id == id,
              self.isPipelineSession(id), session.audioStorageMode != .memoryOnly, session.hasRetryableAudio
        else { return nil }
        return id
    }

    /// A live recording cannot be repeated and a transcription can, so processing makes room:
    /// it stops at its last saved step and continues after the recording.
    private func yieldProcessingToRecording() async {
        guard !self.isYieldingProcessing else { return }
        guard self.isFinishingHandback || self.yieldableSessionID != nil else { return }
        self.isYieldingProcessing = true
        defer { self.isYieldingProcessing = false }
        if self.pipelineRun?.reusesLiveText == true {
            let deadline = ContinuousClock.now + self.liveTextFinishGrace
            while self.operationGeneration != nil, ContinuousClock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        // Their callers release the meeting and save its last title before the new recording takes the slot.
        // A handback can be followed by a second pass of the same task (a stale saved step), and a deletion can
        // hold the chance to cancel for a moment, so the chance is looked for until nothing runs.
        while let work = self.stopTask ?? self.retryTask {
            guard let id = self.yieldableSessionID else {
                try? await Task.sleep(for: .milliseconds(20))
                await Task.yield()
                continue
            }
            self.waitingProcessing.add(.init(sessionID: id, languageCode: self.pipelineRun?.languageCode))
            self.resumedProcessing = nil
            self.processingLogger("Meeting processing yields_to_recording session=\(id)")
            work.cancel()
            // It may have finished or failed on its own before noticing; then nothing waits.
            if case let .failure(error) = await work.result, error is CancellationError {} else {
                self.waitingProcessing.remove(id)
            }
            await Task.yield()
        }
        await self.waitForOtherEdits()
    }

    /// One transcription runs at a time, so a retry asked for meanwhile takes its turn after it.
    var canQueueProcessing: Bool {
        (self.stopTask != nil || self.retryTask != nil) && !self.isRecording && !self.isYieldingProcessing
            && self.interruptionTask == nil && self.terminationTask == nil
    }

    /// Returns false when nothing is being finished and the retry can start at once.
    /// A meeting whose result is already saved can be asked for again while its microphone is returned.
    func queueProcessing(sessionID: MeetingSessionID, languageCode: String? = nil) -> Bool {
        guard self.canQueueProcessing, !self.isPipelineSession(sessionID) || self.isFinishingHandback else { return false }
        self.waitingProcessing.add(.init(sessionID: sessionID, languageCode: languageCode))
        return true
    }

    /// The caller of Stop or Retry gets the meeting as it was put aside, not an error.
    private func yieldedSession(_ sessionID: MeetingSessionID, error: Error) -> MeetingSession? {
        guard error is CancellationError, self.waitingProcessing.contains(sessionID) else { return nil }
        if let active = self.activeSession, active.id == sessionID { return active }
        return self.latestCompletedSession.flatMap { $0.id == sessionID ? $0 : nil }
    }

    /// Continues put-aside transcriptions one by one while no recording or other processing runs.
    /// A recovery offer nobody answered yet stays: continuing another meeting would dismiss it.
    private func continueWaitingProcessing() {
        guard !self.waitingProcessing.isEmpty, self.resumeTask == nil, self.terminationTask == nil else { return }
        self.resumeTask = Task { @MainActor [weak self] in
            defer { self?.resumeTask = nil }
            while !Task.isCancelled {
                guard let self else { return }
                if self.setsAsideFailures { await self.setAsideFailureHoldingTheQueue() }
                guard let next = self.nextWaitingProcessing else { return }
                let finishedID: MeetingSessionID? = if case let .completed(id) = self.state { id } else { nil }
                self.resumedProcessing = .init(sessionID: next.sessionID, finishedSessionID: finishedID)
                do {
                    _ = try await self.retryProcessing(sessionID: next.sessionID, languageCode: next.languageCode)
                } catch where MeetingWaitingProcessing.isTemporaryRefusal(error) && self.waitingProcessing.contains(next.sessionID) {
                    try? await Task.sleep(for: self.waitingProcessingRetryDelay)
                } catch {
                    // The meeting keeps its Retry button.
                    if self.nextWaitingProcessing == next { self.waitingProcessing.remove(next.sessionID) }
                }
            }
        }
    }

    /// The meeting on the slot failed, whether it was just stopped or continued from the queue. It keeps its
    /// audio and Retry on its own page, so the meetings behind it go on.
    private func setAsideFailureHoldingTheQueue() async {
        // An edit of another meeting holds the slot only for the length of its save.
        while self.isMutatingSession || self.isDeleting, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let id = self.activeSession?.id, !self.waitingProcessing.contains(id) else { return }
        self.setAsideUnseenFailure(id)
        if self.activeSession == nil { self.waitingProcessing.passedFailureID = id }
    }

    private var nextWaitingProcessing: MeetingWaitingProcessing.Entry? {
        guard !self.hasBlockingActivityTask, !self.isYieldingProcessing, !self.isRecording, !self.isProcessing else { return nil }
        if let offer = self.activeSession, !self.waitingProcessing.contains(offer.id) { return nil }
        return self.waitingProcessing.next(activeSessionID: self.activeSession?.id)
    }

    /// The privacy model never loads beside capture or transcription models.
    private var isPrivacyModelHeldBack: Bool {
        self.isRecording || self.isProcessing || self.stopTask != nil || self.retryTask != nil
    }

    /// Delete Audio rewrites a protected transcript with the privacy model, so it waits for capture
    /// and transcription on any meeting; other meetings' audio can be deleted meanwhile.
    func canDeleteAudio(of session: MeetingSession) -> Bool {
        session.isScreenRecording != true && self.canMutateSession(session.id) && (session.piiRedactionEnabled != true || !self.isPrivacyModelHeldBack)
    }
}

private extension MeetingSessionCoordinator {
    /// A meeting app that can no longer be captured cannot resume the call. Stop like any other
    /// unexpected stop, then transcribe the preserved audio through the same path as the Retry button.
    /// If that cannot start, the session keeps its usual retry offer.
    func routeCaptureEvent(_ event: MeetingCaptureEvent, generation: UUID) {
        guard case let .sourceApplicationEnded(detail) = event else {
            self.handleCaptureEvent(event, generation: generation)
            return
        }
        guard self.captureGeneration == generation, let sessionID = self.activeSession?.id else { return }
        self.handleCaptureEvent(
            .interrupted(kind: .captureStoppedUnexpectedly, trackID: nil, detail: detail),
            generation: generation
        )
        guard let interruption = self.interruptionTask else { return }
        Task { @MainActor [weak self] in
            await interruption.value
            guard let self, self.terminationTask == nil,
                  let session = self.activeSession, session.id == sessionID,
                  session.state == .interrupted, session.hasRetryableAudio
            else { return }
            do {
                _ = try await self.retryProcessing(sessionID: sessionID)
            } catch {
                DebugLogger.shared.log("Meeting \(sessionID): transcription after the meeting app ended did not start: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))")
            }
        }
    }
}

extension MeetingSessionCoordinator {
    /// `order` is the full list Settings shows, so ties follow it even before the user reorders.
    private func calendarEvents(start: Date, end: Date?) async -> (events: [MeetingCalendarEvent], order: [String])? {
        let queryEnd = (end ?? start).addingTimeInterval(MeetingCalendarEventMatcher.earlyStart)
        return await self.calendarProvider.recordingInvitations(
            from: start,
            to: queryEnd,
            finishing: end != nil,
            excluding: self.settings.meetingCalendarDisabledIDs,
            order: self.settings.meetingCalendarOrder
        )
    }

    private func canLinkCalendarEvent(to sessionID: MeetingSessionID) -> Bool {
        guard let session = self.activeSession, session.id == sessionID, self.isRecording else { return false }
        return session.calendarLink == nil && session.calendarLinkDeclined != true && self.isCalendarEnabled()
    }

    /// Runs beside capture so a slow calendar read can never delay recording.
    private func scheduleCalendarMatch(for session: MeetingSession) {
        self.calendarMatchTask?.cancel()
        self.calendarChoices = []
        guard self.isCalendarEnabled() else { return }
        self.calendarMatchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var call: MeetingCallLink?
            var savedCall: MeetingCallLink?
            var waited: TimeInterval = 0
            for attempt in 0...self.calendarRetryDelays.count {
                if attempt > 0 {
                    let delay = self.calendarRetryDelays[attempt - 1]
                    try? await Task.sleep(nanoseconds: UInt64(max(0, delay - waited) * 1_000_000_000))
                    waited = delay
                }
                // The user can disconnect Calendar mid-recording, and macOS access stays granted.
                guard self.canLinkCalendarEvent(to: session.id), !Task.isCancelled else {
                    if self.activeSession?.id == session.id, !self.isCalendarEnabled() { self.calendarChoices = [] }
                    return
                }
                // Detection can confirm a call after recording starts, so a missing call is read again.
                if call == nil { call = await self.currentCall(for: session) }
                guard self.canLinkCalendarEvent(to: session.id), !Task.isCancelled else { return }
                guard let (events, order) = await self.calendarEvents(start: session.startedAt, end: nil) else { continue }
                guard !Task.isCancelled, self.canLinkCalendarEvent(to: session.id) else {
                    if self.activeSession?.id == session.id, !self.isCalendarEnabled() { self.calendarChoices = [] }
                    return
                }
                let match = MeetingCalendarEventMatcher.match(
                    events: events,
                    recordingStart: session.startedAt,
                    call: call,
                    calendarOrder: order,
                    requireRoom: self.requiresCalendarRoom(session)
                )
                DebugLogger.shared.log(
                    "Meeting \(session.id): calendar attempt \(attempt + 1) read \(events.count) events for call \(call?.service.rawValue ?? "none"); \(match.logDescription)",
                    source: "Calendar"
                )
                switch match {
                case let .matched(event):
                    await self.saveCalendarContext(call: call, event: event, sessionID: session.id)
                    if self.activeSession?.id == session.id, self.activeSession?.calendarLink != nil { self.calendarChoices = [] }
                    return
                case .none, .choices:
                    if call != savedCall {
                        await self.saveCalendarContext(call: call, event: nil, sessionID: session.id)
                        savedCall = call
                    }
                    guard self.canLinkCalendarEvent(to: session.id) else { return }
                    if case let .choices(events) = match {
                        self.calendarChoices = events.filter { self.calendarProvider.acceptsRecordingEvent($0) }
                    } else {
                        self.calendarChoices = []
                    }
                }
            }
        }
    }

    private func requiresCalendarRoom(_ session: MeetingSession) -> Bool {
        #if os(macOS)
        guard session.mode.capturesComputerAudio,
              let owner = session.capturedApplication ?? self.detectedCallApplication() else { return false }
        return MeetingAppRegistry.isBrowserApp(bundleIdentifier: owner.bundleIdentifier)
        #else
        return false
        #endif
    }

    /// A recording of all computer audio has no captured app, so the call auto-detection confirmed stands in.
    private func currentCall(for session: MeetingSession) async -> MeetingCallLink? {
        guard session.mode.capturesComputerAudio,
              let application = session.capturedApplication ?? self.detectedCallApplication()
        else { return nil }
        if application.capturesAllInstances == true || application.processID == nil,
           let confirmed = self.detectedCallApplication(),
           confirmed.bundleIdentifier == application.bundleIdentifier, confirmed.processID != nil {
            return await self.readCallLink(confirmed)
        }
        return await self.readCallLink(application)
    }

    /// A link missed here is retried when processing finishes.
    private func saveCalendarContext(call: MeetingCallLink?, event: MeetingCalendarEvent?, sessionID: MeetingSessionID) async {
        guard call != nil || event != nil, self.canLinkCalendarEvent(to: sessionID) else { return }
        _ = try? await self.updateRecordingCalendarLink(sessionID: sessionID) {
            guard !Task.isCancelled, self.isCalendarEnabled(), $0.calendarLink == nil, $0.calendarLinkDeclined != true,
                  event.map({ self.calendarProvider.acceptsRecordingEvent($0) }) ?? true
            else { throw CancellationError() }
            $0.callLink = call
            if let event, $0.calendarLink == nil, $0.calendarLinkDeclined != true {
                $0.linkCalendarEvent(event, source: .automatic)
            }
        }
    }

    @discardableResult
    func chooseCalendarEvent(_ event: MeetingCalendarEvent, sessionID: MeetingSessionID, expectedOwnership: MeetingProfileOwnership? = nil) async throws -> MeetingSession {
        let session = try await self.updateRecordingCalendarLink(sessionID: sessionID, expectedOwnership: expectedOwnership) {
            guard self.calendarProvider.acceptsRecordingEvent(event) else { throw CancellationError() }
            $0.linkCalendarEvent(event, source: .user)
        }
        self.calendarChoices = []
        return session
    }

    @discardableResult
    func declineCalendarEvent(sessionID: MeetingSessionID, expectedOwnership: MeetingProfileOwnership? = nil) async throws -> MeetingSession {
        let previous = self.activeSession?.calendarLink?.event
        let session = try await self.updateRecordingCalendarLink(sessionID: sessionID, expectedOwnership: expectedOwnership) {
            $0.unlinkCalendarEvent(declined: true)
        }
        self.calendarChoices = previous.map { [$0] } ?? []
        return session
    }

    /// Follows `renameRecordingSession`: the serialized queue keeps this save behind newer audio state.
    private func updateRecordingCalendarLink(
        sessionID: MeetingSessionID,
        expectedOwnership: MeetingProfileOwnership? = nil,
        _ update: (inout MeetingSession) throws -> Void
    ) async throws -> MeetingSession {
        // The audio sweep started with recording, or another calendar save, can hold the gate briefly.
        for _ in 0..<10 {
            guard self.activeSession?.id == sessionID, self.isRecording else { break }
            if !self.isMutatingSession, !self.hasBlockingActivityTask, !self.isDeleting { break }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard !self.isMutatingSession, !self.hasBlockingActivityTask, !self.isDeleting,
              var session = self.activeSession, session.id == sessionID, self.isRecording
        else { throw MeetingCoordinatorError.activityInProgress }
        // Pichi: a choice made for one profile's recording never changes another profile's meeting.
        try Self.validateCorrectionOwnership(session, expected: expectedOwnership)
        self.isMutatingSession = true
        defer { self.releaseMutationGate() }
        try update(&session)
        self.activeSession = session
        try await self.persistence.save(session)
        if let current = self.activeSession, current.id == sessionID { return current }
        return session
    }

    private func finalizeCalendarContext(_ session: inout MeetingSession) async {
        self.calendarChoices = []
        // A meeting the user picked stays; one the app picked while recording is checked against the full recording.
        guard session.calendarLink?.source != .user, session.calendarLinkDeclined != true, self.isCalendarEnabled() else { return }
        if let linked = session.calendarLink?.event, linked.isDirectInvitation {
            if let end = session.endedAt, MeetingCalendarEventMatcher.overlap(linked, start: session.startedAt, end: end) == 0 {
                session.unlinkCalendarEvent(declined: false)
            }
            return
        }
        guard let end = session.endedAt,
              let (events, order) = await self.calendarEvents(start: session.startedAt, end: end),
              self.isCalendarEnabled(), !Task.isCancelled else { return }
        let match = MeetingCalendarEventMatcher.match(
            events: events,
            recordingStart: session.startedAt,
            recordingEnd: session.endedAt,
            call: session.callLink,
            calendarOrder: order,
            requireRoom: self.requiresCalendarRoom(session)
        )
        if case let .matched(event) = match {
            if event.id != session.calendarLink?.event.id { session.linkCalendarEvent(event, source: .automatic) }
        } else if let linked = session.calendarLink?.event, let end = session.endedAt,
                  MeetingCalendarEventMatcher.overlap(linked, start: session.startedAt, end: end) == 0
        {
            // Linked as it was about to start, but the recording ended first.
            session.unlinkCalendarEvent(declined: false)
        }
    }
}
