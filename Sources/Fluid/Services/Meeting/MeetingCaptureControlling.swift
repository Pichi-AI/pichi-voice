@preconcurrency import AVFoundation
import CoreMedia
import Foundation

nonisolated protocol MeetingCaptureControlling: Sendable {
    var recordingTimePolicy: MeetingRecordingTimePolicy? { get }
    /// Any user-facing permission request must complete before the coordinator reserves
    /// the exclusive ASR meeting lease.
    func preflightPermissions() async throws

    /// Optional: gets the microphone ready, without opening a file or taking sound, while the rest of
    /// a start goes on. That meeting's `start` uses it; a start that ends without one gives it back
    /// with `discardPreparedInput`.
    func prepareInput(sessionID: MeetingSessionID, configuration: MeetingCaptureConfiguration) async
    func discardPreparedInput(sessionID: MeetingSessionID) async

    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult
    #if os(macOS)
    /// Takes effect immediately, so quick pause/resume presses cannot be applied out of order.
    nonisolated func setPaused(_ paused: Bool)
    func setMicrophoneManuallyMuted(_ muted: Bool, sessionID: MeetingSessionID) async throws
    #endif
    func shutdownForTermination() async
}

nonisolated extension MeetingCaptureControlling {
    var recordingTimePolicy: MeetingRecordingTimePolicy? { nil }
    func prepareInput(sessionID: MeetingSessionID, configuration: MeetingCaptureConfiguration) async {}
    func discardPreparedInput(sessionID: MeetingSessionID) async {}
}

#if os(macOS)
nonisolated extension MeetingCaptureControlling {
    func setMicrophoneManuallyMuted(_ muted: Bool, sessionID: MeetingSessionID) async throws {
        throw MeetingCaptureError.noActiveCapture
    }
}
#endif


nonisolated enum MeetingCaptureError: LocalizedError {
    case captureAlreadyActive
    case noActiveCapture
    case wrongActiveSession
    case applicationNotSelected
    case applicationUnavailable(String)
    /// Recovery found several running copies of the app and cannot tell which one holds the call.
    case applicationAmbiguous(String)
    case noCaptureDisplay
    case microphoneUnavailable
    case microphonePermissionDenied
    case screenCapturePermissionDenied(String)
    case insufficientDiskSpace
    case captureStartFailed(String)
    case captureStopFailed(String, partialResult: MeetingCaptureStopResult)
    case unsupportedAudioFormat
    case writerFailed(String)

    var errorDescription: String? {
        switch self {
        case .captureAlreadyActive:
            return AppLocalization.text("Another meeting recording is already active.")
        case .noActiveCapture:
            return AppLocalization.text("There is no active meeting recording.")
        case .wrongActiveSession:
            return AppLocalization.text("A different meeting recording is active.")
        case .applicationNotSelected:
            return AppLocalization.text("Choose the application that contains the online meeting.")
        case let .applicationUnavailable(name):
            return AppLocalization.format("%@ is no longer available to record.", name)
        case let .applicationAmbiguous(name):
            return AppLocalization.format("More than one %@ is running, so recording could not tell which one has the call.", name)
        case .noCaptureDisplay:
            return AppLocalization.text("No display is available for meeting-audio capture.")
        case .microphoneUnavailable:
            return AppLocalization.text("The selected microphone is unavailable.")
        case .microphonePermissionDenied:
            return AppLocalization.text("Microphone permission is required to record this meeting.")
        case let .screenCapturePermissionDenied(detail):
            return AppLocalization.format("Screen & System Audio permission is required. %@", detail)
        case .insufficientDiskSpace:
            return AppLocalization.text("Not enough free space is available for PCM meeting capture. Free space for at least a one-hour recording and processing workspace, then try again.")
        case let .captureStartFailed(detail):
            return AppLocalization.format("Meeting recording could not start. %@", detail)
        case let .captureStopFailed(detail, _):
            return AppLocalization.format("Meeting recording could not stop cleanly. %@", detail)
        case .unsupportedAudioFormat:
            return AppLocalization.text("The selected audio source uses an unsupported format.")
        case let .writerFailed(detail):
            return AppLocalization.format("Meeting audio could not be saved. %@", detail)
        }
    }
}


nonisolated struct MeetingMicrophoneCatalogSnapshot: Sendable, Equatable {
    var identities: [MeetingMicrophoneIdentity]
    var defaultCoreAudioUID: String?
}


/// Incremental PCM ownership for the strict no-audio-file mode. The existing processing
/// pipeline constructs this consumer with a frozen model selection and durable text checkpoints.
/// Enqueue must be bounded; false is terminal rejection, never permission to use a file fallback.
nonisolated protocol MeetingMemoryAudioConsuming: Sendable {
    /// A safe localized reason, without provider error payloads or transcript content.
    var rejectionReason: String? { get }
    func enqueue(_ sampleBuffer: CMSampleBuffer) -> Bool
    /// The same bounded admission with its outcome. A consumer that cannot keep up may shed
    /// a counted interval instead of ending: that packet reaches neither live recognition nor
    /// source activity, like an absent source interval, and later audio is admitted again.
    func admit(_ sampleBuffer: CMSampleBuffer) -> MeetingMemoryAudioAdmission
    func finish() async throws
}

nonisolated extension MeetingMemoryAudioConsuming {
    var rejectionReason: String? { nil }
    func admit(_ sampleBuffer: CMSampleBuffer) -> MeetingMemoryAudioAdmission {
        self.enqueue(sampleBuffer) ? .accepted : .rejected
    }
}

/// `shed` keeps the consumer open: the recording is untouched and only live coverage of this
/// packet is lost. `rejected` is terminal.
nonisolated enum MeetingMemoryAudioAdmission: Sendable, Equatable {
    case accepted, shed, rejected
}

// Capture events are runtime contracts, independent of persisted meeting codecs.
nonisolated enum MeetingCaptureEvent: Sendable {
    /// Explicit local investigation only; never persisted as a session interruption.
    case audioComparisonProbeStarted(MeetingAudioComparisonProbe)
    case trackHealth(trackID: MeetingAudioTrackID, health: MeetingTrackHealth)
    /// Presentation-only status. The writer owns persisted capture eras; this cannot restart capture.
    case microphoneEchoProtectionChanged(MeetingMicrophoneEchoProtection)
    #if os(macOS)
    /// Effective microphone recording status after local intent and conference transitions.
    case microphoneMuteStateChanged(MeetingMicrophoneMuteState)
    case callMicrophoneObservationBound
    case callMicrophoneSynchronizationChanged(Bool)
    case callMicrophoneMuteSeen
    #endif
    case chunkFinalized(trackID: MeetingAudioTrackID, chunk: MeetingAudioChunk, format: MeetingAudioFormat)
    case interrupted(kind: MeetingInterruptionKind, trackID: MeetingAudioTrackID?, detail: String?)
    /// The captured meeting app is no longer available to capture (for example the host ended the call),
    /// and stream recovery could not re-attach to it. Persisted as `captureStoppedUnexpectedly`, but the call
    /// is over: the coordinator transcribes the preserved audio instead of waiting for a manual retry.
    /// Pichi's recovery retries an unavailable app without limit, so capture does not report this yet.
    case sourceApplicationEnded(detail: String?)
    /// Live recognition shed an interval that the recording kept, and continues. The session
    /// stores the coverage receipt with this detail; Stop takes one pass over saved audio.
    case liveAudioShed(trackID: MeetingAudioTrackID?, detail: String)
    /// `ack` is `nil` for downgrades — the mic is already dead, no race to gate on.
    case captureMethodChanged(trackID: MeetingAudioTrackID, method: MeetingAudioTrackCaptureMethod, ack: MeetingCaptureMethodChangeAck?)
}

/// Capture-side receipt independent of UI/event-delivery scheduling. Stop must carry a
/// processing omission even if the MainActor has not consumed the notification yet.
final nonisolated class MeetingCaptureContinuityState: @unchecked Sendable {
    private let lock = NSLock()
    private var deferred = false
    private var coverageIncomplete = false
    private var shed = false
    func observe(_ event: MeetingCaptureEvent) {
        switch event {
        case .interrupted(.liveTranscriptionDeferred, _, _): self.lock.withLock { self.deferred = true }
        case .interrupted(.transcriptCoverageIncomplete, _, _): self.lock.withLock { self.coverageIncomplete = true }
        case .liveAudioShed: self.lock.withLock { self.coverageIncomplete = true; self.shed = true }
        default: break
        }
    }
    var transcriptionDeferred: Bool { self.lock.withLock { self.deferred } }
    var liveCoverageIncomplete: Bool { self.lock.withLock { self.coverageIncomplete } }
    var liveAudioShed: Bool { self.lock.withLock { self.shed } }
}
