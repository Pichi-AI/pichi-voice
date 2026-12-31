import CryptoKit
import Foundation

typealias MeetingSessionID = UUID
typealias MeetingAudioTrackID = UUID
typealias MeetingAudioChunkID = UUID
typealias SessionSpeakerID = UUID
typealias MeetingTranscriptSegmentID = UUID

nonisolated enum MeetingLanguageCode {
    static func isValid(_ value: String) -> Bool {
        value == "auto" || (value.utf8.count <= 35 && value.range(of: "^[A-Za-z]{2,8}(?:-[A-Za-z0-9]{1,8})*$", options: .regularExpression) != nil)
    }
}

nonisolated enum MeetingCaptureMode: String, Codable, CaseIterable {
    case onlineCall
    case systemAudio
    /// Pichi retains active microphone-only recording as well as older sessions.
    case inRoom

    var capturesComputerAudio: Bool {
        self != .inRoom
    }
}

/// Capture intent is independent of the process that triggered meeting detection.
nonisolated enum MeetingApplicationAudioScope: String, Codable {
    case selectedApplication
    case systemAudio
}

nonisolated enum MeetingApplicationAudioSource {
    case application(MeetingApplicationIdentity)
    case systemAudio
}

nonisolated enum MeetingAudioStorageMode: String, Codable {
    case retainedFiles
    case memoryOnly
}

/// Timing of speaker analysis is separate from audio retention and the selected ASR model.
nonisolated enum MeetingSpeakerProcessingMode: String, Codable, CaseIterable, Hashable {
    case afterRecording
    case streaming
}

nonisolated enum MeetingSessionState: String, Codable {
    case preparing
    case recording
    case recordingDegraded
    case stopping
    case processing
    case completed
    case interrupted
    case failed
}

nonisolated enum MeetingAudioTrackKind: String, Codable, CaseIterable {
    case applicationAudio
    case microphone
}

nonisolated enum MeetingTrackHealthStatus: String, Codable {
    case waiting
    case healthy
    case degraded
    case unavailable
    case stopped
}

nonisolated enum MeetingInterruptionKind: String, Codable {
    case sourceLost
    case sourceRecovered
    case applicationExited
    case microphoneDisconnected
    case microphoneChanged
    case permissionRevoked
    case sleep
    case wake
    case clockDiscontinuity
    case lowDiskSpace
    case diskExhausted
    case appTermination
    case captureStoppedUnexpectedly
    case writerBackpressure
    case writerFailure
    case metadataPersistenceDelayed
    case metadataPersistenceRecovered
    case liveTranscriptionDeferred
    case voiceProcessingDeclined
    case voiceProcessingConfigurationChanged
    case voiceProcessingOverload
    /// Live capture omitted protected input or final processing found incomplete coverage.
    case transcriptCoverageIncomplete
    case echoFilteringUnavailable
    case echoFilteringRestored
}

nonisolated enum MeetingFailureDomain: String, Codable {
    case capture
    case processing
    case persistence
}

nonisolated enum MeetingProcessingStage: String, Codable {
    case pending
    case saving
    case identifyingSpeakers
    case transcribing
    case finalizing
    case completed
}

nonisolated enum MeetingTranscriptStatus: String, Codable {
    case provisional
    case final
}

nonisolated enum MeetingTranscriptCompleteness: String, Codable {
    case complete
    case incompleteTrack
    case noSpeech
    case processingFailed
}

nonisolated enum MeetingTranscriptOverlap: String, Codable {
    case none
    case overlapsOtherTrack
    case ambiguous
}

/// Why a segment does or does not carry a resolved speaker. Additive alongside `speakerID` and
/// `overlap`; optional so pre-fix manifests still decode.
nonisolated enum MeetingTranscriptAttributionState: String, Codable {
    /// A single speaker was confidently resolved.
    case assigned
    /// Two or more speakers overlapped and could not be separated.
    case overlappingSpeakers
    /// No speaker evidence at all, without overlap or timing ambiguity.
    case unassigned
    /// Timing was uncertain, so the text is visible but never confidently assigned.
    case timingUncertain
}

nonisolated enum MeetingTranscriptCoverageGapReason: String, Codable {
    case unprotectedMicrophone
    // Canonical-assembly reasons (C2b2). Additive: old sessions keep decoding, and legacy output
    // still only ever reports `unprotectedMicrophone`.
    case missingOrUnreadableAudio
    case processingFailed
    case processingSkipped
    case providerTruncated
    /// An indivisible unit touched an excluded interval; its admissible portion is incomplete.
    case excludedUnitIncompleteCoverage
    /// Canonical admission rejected the capture era because positive echo-protection provenance
    /// was absent or unsafe. Kept distinct from the legacy `unprotectedMicrophone` label.
    case inadmissibleCaptureEra
}

nonisolated struct MeetingTranscriptCoverageGap: Codable, Equatable {
    var trackID: MeetingAudioTrackID
    var start: TimeInterval
    var end: TimeInterval
    var reason: MeetingTranscriptCoverageGapReason
}

nonisolated enum MeetingMicrophoneRole: String, Codable, CaseIterable {
    case personal
    case shared
    case unknown
}

nonisolated struct MeetingRecordingDefaults: Codable, Equatable {
    var isConfigured: Bool
    var mode: MeetingCaptureMode
    var applicationBundleIdentifier: String?
    var applicationDisplayName: String? = nil
    var applicationAudioScope: MeetingApplicationAudioScope? = nil
    /// Only a new explicit app-wide picker choice may widen saved process selection.
    var applicationCapturesAllInstances: Bool? = nil
    var microphoneCaptureDeviceID: String?
    var microphoneCoreAudioUID: String?
    var microphoneRole: MeetingMicrophoneRole
    var languageCode: String? = nil

    static let unconfigured = Self(
        isConfigured: false,
        mode: .systemAudio,
        applicationBundleIdentifier: nil,
        microphoneCaptureDeviceID: nil,
        microphoneCoreAudioUID: nil,
        microphoneRole: .unknown
    )

    /// Preferences without a scope adopt system audio. Historical session/configuration
    /// manifests have a separate legacy interpretation and retain their narrow source.
    var effectiveApplicationAudioScope: MeetingApplicationAudioScope {
        self.applicationAudioScope ?? .systemAudio
    }

    /// A saved bundle is an explicit source; nil means follow the detected call.
    var usesAutomaticApplication: Bool {
        !self.isConfigured || self.applicationBundleIdentifier == nil
    }

    func savedApplication(in identities: [MeetingApplicationIdentity]) -> MeetingApplicationIdentity? {
        guard self.isConfigured, let applicationBundleIdentifier else { return nil }
        return identities.first(where: { $0.bundleIdentifier == applicationBundleIdentifier })
    }

    func savedMicrophone(in identities: [MeetingMicrophoneIdentity]) -> MeetingMicrophoneIdentity? {
        guard self.isConfigured else { return nil }
        return self.microphoneCoreAudioUID.flatMap { coreAudioUID in
            identities.first(where: { $0.coreAudioUID == coreAudioUID })
        } ?? self.microphoneCaptureDeviceID.flatMap { captureDeviceID in
            identities.first(where: { $0.captureDeviceID == captureDeviceID })
        }
    }
}

nonisolated struct MeetingApplicationIdentity: Codable, Equatable {
    var bundleIdentifier: String
    var processID: Int32?
    var displayName: String
    var displayID: UInt32?
    /// The specific window auto-detection found evidence in. Additive/optional so pre-existing
    /// manifests still decode (synthesized Codable uses decodeIfPresent/encodeIfPresent for
    /// Optional properties). This remains detection evidence; selected-application audio follows
    /// the resolved process across window changes instead of binding capture to this window.
    var windowID: UInt32?
    /// Explicit app-wide choice; nil retains the exact-process meaning of older sessions.
    var capturesAllInstances: Bool? = nil

    init(
        bundleIdentifier: String,
        processID: Int32? = nil,
        displayName: String,
        displayID: UInt32? = nil,
        windowID: UInt32? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.processID = processID
        self.displayName = displayName
        self.displayID = displayID
        self.windowID = windowID
    }
}

nonisolated struct MeetingMicrophoneIdentity: Codable, Equatable {
    /// Stable product-selection identifier. New identities use the Core Audio UID;
    /// manifests written before identity schema 2 may contain an AVCaptureDevice uniqueID.
    var captureDeviceID: String
    /// Stable Core Audio UID used by VPIO and FluidVoice microphone preferences.
    var coreAudioUID: String?
    /// Resolved only inside an AVFoundation/ScreenCaptureKit capture adapter, after
    /// the dictation-to-meeting audio handoff has completed.
    var avCaptureDeviceID: String?
    /// Nil identifies a legacy manifest whose `captureDeviceID` may be an AV uniqueID.
    var identitySchemaVersion: Int?
    var displayName: String
    var role: MeetingMicrophoneRole

    init(
        captureDeviceID: String,
        coreAudioUID: String? = nil,
        avCaptureDeviceID: String? = nil,
        identitySchemaVersion: Int? = 2,
        displayName: String,
        role: MeetingMicrophoneRole = .unknown
    ) {
        self.captureDeviceID = captureDeviceID
        self.coreAudioUID = coreAudioUID
        self.avCaptureDeviceID = avCaptureDeviceID
        self.identitySchemaVersion = identitySchemaVersion
        self.displayName = displayName
        self.role = role
    }
}

/// Pure decision for the new-meeting sheet's default microphone. Semantic ownership is legacy
/// metadata only; all new selections are neutral.
nonisolated enum MeetingMicrophonePreselection {
    static func select(
        identities: [MeetingMicrophoneIdentity],
        savedDeviceID: String?,
        savedRole: MeetingMicrophoneRole,
        systemDefaultUID: String?,
        preferredInputUID: String?,
        systemDefaultCaptureID: String?
    ) -> (deviceID: String?, role: MeetingMicrophoneRole) {
        let matched = systemDefaultUID.flatMap { uid in
            identities.first(where: { $0.coreAudioUID == uid })
        } ?? preferredInputUID.flatMap { uid in
            identities.first(where: { $0.coreAudioUID == uid })
        } ?? systemDefaultCaptureID.flatMap { captureID in
            identities.first(where: { $0.captureDeviceID == captureID })
        } ?? identities.first

        guard let matched else { return (nil, .unknown) }
        _ = savedDeviceID
        _ = savedRole
        return (matched.captureDeviceID, .unknown)
    }
}

nonisolated struct MeetingPlatformProfile: Codable, Equatable {
    var identifier: String
    var displayName: String
    var version: Int

    init(identifier: String, displayName: String, version: Int = 1) {
        self.identifier = identifier
        self.displayName = displayName
        self.version = version
    }
}

/// The existing storage preflight freezes local encryption separately from publication privacy.
/// This contains no inference or transport selection.
nonisolated struct MeetingCapturePersistencePolicy: Equatable {
    var requiresEncryptedPersistence = false
    var requiresPIIRedaction = false
}

#if os(macOS)
/// One explicit selection in the recording UI. Window titles and consent never travel
/// with a saved configuration, a retry, an API request or a recording manifest.
nonisolated struct MeetingVideoWindow: Equatable, Sendable {
    let id: UInt32
    let processID: Int32
    let bundleID: String
    let application: String
    let title: String
    let generation: UUID

    /// Only the separate screen recorder sets this. A meeting keeps its title-bound consent.
    nonisolated struct Bounds: Equatable, Sendable {
        let rect: CGRect
        // Standalone consumers of this model import only Foundation.
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.rect.origin.x == rhs.rect.origin.x && lhs.rect.origin.y == rhs.rect.origin.y &&
                lhs.rect.size.width == rhs.rect.size.width && lhs.rect.size.height == rhs.rect.size.height
        }
    }

    nonisolated struct Display: Equatable, Sendable {
        let id: UInt32
        let bounds: Bounds
        var frame: CGRect { bounds.rect }
        let rotation: Double
        let serial: UInt32
    }

    nonisolated enum ScreenSelection: Equatable, Sendable {
        case display(Display)
        case region(Display, Bounds)
        case window(startedMicros: UInt64)
        case application(Display, startedMicros: UInt64)
    }

    var screenSelection: ScreenSelection? = nil

    func belongs(to source: MeetingApplicationIdentity?) -> Bool {
        guard let source else { return true }
        return source.bundleIdentifier == bundleID && (source.capturesAllInstances == true || source.processID == processID)
    }
}

extension MeetingVideoWindow: Codable {
    nonisolated init(from decoder: Decoder) throws {
        throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Local selection required"))
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encodeNil()
    }
}
#endif

nonisolated struct MeetingCaptureConfiguration: Codable, Equatable {
    static let defaultChunkDuration: TimeInterval = 60

    var mode: MeetingCaptureMode
    var title: String
    var languageCode: String
    var platform: MeetingPlatformProfile?
    var application: MeetingApplicationIdentity?
    var applicationAudioScope: MeetingApplicationAudioScope? = nil
    var microphone: MeetingMicrophoneIdentity
    var chunkDuration: TimeInterval
    var timestampDefaultTitle: Bool? = nil
    /// Optional for existing encoded configuration records. Absence keeps retained audio.
    var audioStorageMode: MeetingAudioStorageMode? = nil
    /// Only true for recordings that opt into masking before audio reaches storage.
    var maskSavedVoices: Bool? = nil
    var speakerLabelsEnabled: Bool? = nil
    /// Optional so existing capture snapshots retain after-recording behavior.
    var speakerProcessingMode: MeetingSpeakerProcessingMode? = nil
    var piiRedactionEnabled: Bool? = nil
    /// Frozen at macOS capture admission. Missing from older configurations, which followed the call.
    var followCallMicrophone: Bool?
    /// Opt-in for the bound call only. Absence never authorizes reading names.
    var useCallSpeakerNames: Bool? = nil
    /// The user's own names in calls as typed, frozen with the choice above.
    var callOwnNames: String? = nil
    /// A frozen local data-handling requirement, independent of the inference backend.
    var requiresEncryptedPersistence: Bool? = nil
    /// An explicit request override, separate from ambient saved-backend preferences.
    /// Nil keeps the selected speech model's registered route.
    var transcriptionBackendID: String? = nil
    /// Where the recording is made, named by the app that started it through the Local API.
    var locationName: String? = nil
    /// That app's own reference to the recording; never interpreted.
    var externalID: String? = nil
    /// False for a start from such an app: the person is on the way back to it, so Pichi asks
    /// for nothing. Nil asks for location access when a recording needs it, as the Record button does.
    var mayAskForLocationAccess: Bool? = nil
    #if os(macOS)
    var windowVideo: MeetingVideoWindow?
    /// The choice for this recording alone. Nil follows the general setting.
    var recordsCallWindow: Bool?
    #endif

    init(
        mode: MeetingCaptureMode,
        title: String,
        languageCode: String = "en",
        platform: MeetingPlatformProfile? = nil,
        application: MeetingApplicationIdentity? = nil,
        applicationAudioScope: MeetingApplicationAudioScope? = nil,
        microphone: MeetingMicrophoneIdentity,
        chunkDuration: TimeInterval = Self.defaultChunkDuration,
        timestampDefaultTitle: Bool = false,
        audioStorageMode: MeetingAudioStorageMode = .retainedFiles,
        maskSavedVoices: Bool = false,
        speakerLabelsEnabled: Bool = true,
        speakerProcessingMode: MeetingSpeakerProcessingMode = .afterRecording,
        piiRedactionEnabled: Bool = false,
        transcriptionBackendID: String? = nil,
        requiresEncryptedPersistence: Bool = false
    ) {
        self.mode = mode
        self.title = title
        self.languageCode = languageCode
        self.platform = platform
        self.application = application
        self.applicationAudioScope = applicationAudioScope
        self.microphone = microphone
        self.chunkDuration = max(60, chunkDuration)
        self.timestampDefaultTitle = timestampDefaultTitle
        self.audioStorageMode = audioStorageMode
        self.maskSavedVoices = audioStorageMode == .retainedFiles && maskSavedVoices ? true : nil
        self.speakerLabelsEnabled = speakerLabelsEnabled
        self.speakerProcessingMode = speakerProcessingMode == .streaming ? .streaming : nil
        self.piiRedactionEnabled = piiRedactionEnabled
        self.transcriptionBackendID = transcriptionBackendID
        self.requiresEncryptedPersistence = requiresEncryptedPersistence ? true : nil
    }

    func validate() throws {
        guard MeetingLanguageCode.isValid(self.languageCode) else {
            throw MeetingModelValidationError.unsupportedLanguage
        }
        guard !self.microphone.captureDeviceID.isEmpty else {
            throw MeetingModelValidationError.missingMicrophone
        }
        try Self.validateAudioSource(
            mode: self.mode, scope: self.effectiveApplicationAudioScope, application: self.application
        )
    }

    static func validateAudioSource(
        mode: MeetingCaptureMode,
        scope: MeetingApplicationAudioScope,
        application: MeetingApplicationIdentity?
    ) throws {
        if mode == .inRoom {
            guard application == nil, scope != .systemAudio else {
                throw MeetingModelValidationError.unexpectedInRoomApplication
            }
        } else if mode == .systemAudio || scope == .systemAudio {
            guard application == nil else { throw MeetingModelValidationError.unexpectedSystemAudioApplication }
        } else if application == nil {
            throw MeetingModelValidationError.missingOnlineApplication
        }
    }

    var effectiveApplicationAudioScope: MeetingApplicationAudioScope {
        self.mode == .systemAudio ? .systemAudio : (self.applicationAudioScope ?? .selectedApplication)
    }

    var effectiveSpeakerProcessingMode: MeetingSpeakerProcessingMode {
        self.speakerProcessingMode ?? .afterRecording
    }

    var applicationAudioSource: MeetingApplicationAudioSource? {
        if self.mode == .systemAudio { return .systemAudio }
        guard self.mode == .onlineCall else { return nil }
        if self.effectiveApplicationAudioScope == .systemAudio { return .systemAudio }
        return self.application.map(MeetingApplicationAudioSource.application)
    }
}

nonisolated struct MeetingMediaTime: Codable, Equatable, Comparable {
    var value: Int64
    var timescale: Int32

    var seconds: TimeInterval {
        guard self.timescale > 0 else { return 0 }
        return TimeInterval(self.value) / TimeInterval(self.timescale)
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.seconds < rhs.seconds
    }
}

/// Frozen capture-clock semantics. Absence retains the original sample-clock recording contract.
nonisolated enum MeetingRecordingTimePolicy: String, Codable {
    case hostMonotonicV1
}

nonisolated enum MeetingRecordingTimePolicyError: LocalizedError, Equatable {
    case legacyProcessingUnsupported(MeetingRecordingTimePolicy)
    var errorDescription: String? {
        AppLocalization.text("Choose a transcription engine that supports recording time alignment.")
    }
}

/// One measured affine interval from chunk-local PCM frames to absolute monotonic host time.
/// Fractional frame boundaries survive conversion to another native or analysis sample rate.
nonisolated struct MeetingAudioClockSpan: Codable, Equatable {
    var frameStart: Double
    var frameEnd: Double
    var hostStart: MeetingMediaTime
    var hostEnd: MeetingMediaTime
    var discontinuityBefore: Bool = false

    init(frameStart: Double, frameEnd: Double, hostStart: MeetingMediaTime,
         hostEnd: MeetingMediaTime, discontinuityBefore: Bool = false) {
        self.frameStart = frameStart; self.frameEnd = frameEnd
        self.hostStart = hostStart; self.hostEnd = hostEnd
        self.discontinuityBefore = discontinuityBefore
    }

    private enum CodingKeys: String, CodingKey {
        case frameStart, frameEnd, hostStart, hostEnd, discontinuityBefore
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.frameStart = try c.decode(Double.self, forKey: .frameStart)
        self.frameEnd = try c.decode(Double.self, forKey: .frameEnd)
        self.hostStart = try c.decode(MeetingMediaTime.self, forKey: .hostStart)
        self.hostEnd = try c.decode(MeetingMediaTime.self, forKey: .hostEnd)
        self.discontinuityBefore = try c.decodeIfPresent(Bool.self, forKey: .discontinuityBefore) ?? false
    }
}

nonisolated struct MeetingAudioClockMapping: Codable, Equatable {
    var version: Int = 1
    var frameCount: Int64
    var spans: [MeetingAudioClockSpan]

    var identityFingerprint: String {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self) else { return "invalid-clock-mapping" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    init(version: Int = 1, frameCount: Int64, spans: [MeetingAudioClockSpan]) {
        self.version = version; self.frameCount = frameCount; self.spans = spans
    }
    private enum CodingKeys: String, CodingKey { case version, frameCount, spans }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        self.frameCount = try c.decode(Int64.self, forKey: .frameCount)
        self.spans = try c.decode([MeetingAudioClockSpan].self, forKey: .spans)
    }
}

nonisolated struct MeetingTimebaseMetadata: Codable, Equatable {
    var startedHostTime: UInt64
    var machTimebaseNumerator: UInt32
    var machTimebaseDenominator: UInt32
    var firstPresentationTime: MeetingMediaTime?
    var recordingTimePolicy: MeetingRecordingTimePolicy? = nil
    var endedHostTime: UInt64? = nil
}

nonisolated struct MeetingAudioFormat: Codable, Equatable {
    var codec: String
    var sampleRate: Double
    var channelCount: Int
    var bitRate: Int?
}

nonisolated struct MeetingAudioDiscontinuity: Codable, Equatable {
    var kind: MeetingInterruptionKind
    var presentationTime: MeetingMediaTime?
    var gapSeconds: TimeInterval?
    var detail: String?
}

nonisolated enum MeetingAudioChunkFinalizationState: String, Codable {
    case writing
    case finalized
    case failed
}

nonisolated struct MeetingAudioChunk: Codable, Identifiable, Equatable {
    var id: MeetingAudioChunkID
    var sequence: Int
    /// Relative to the session directory so sessions can be moved or exported safely.
    var relativeFilePath: String
    var presentationStart: MeetingMediaTime
    var presentationEnd: MeetingMediaTime
    var discontinuities: [MeetingAudioDiscontinuity]
    var sha256: String
    var byteCount: Int64
    var finalizationState: MeetingAudioChunkFinalizationState
    /// P0a additive metadata. Nil is deliberately omitted to preserve the legacy JSON shape.
    /// Once a later activation writes these fields, old-build-read-new compatibility is not
    /// claimed; this P0a slice writes none of them from production capture.
    var audioSchemaVersion: Int? = nil
    var captureAnalysisAsset: MeetingAudioAsset? = nil
    var playbackArchiveAsset: MeetingAudioAsset? = nil
    var clockMapping: MeetingAudioClockMapping? = nil

    init(
        id: MeetingAudioChunkID,
        sequence: Int,
        relativeFilePath: String,
        presentationStart: MeetingMediaTime,
        presentationEnd: MeetingMediaTime,
        discontinuities: [MeetingAudioDiscontinuity],
        sha256: String,
        byteCount: Int64,
        finalizationState: MeetingAudioChunkFinalizationState,
        audioSchemaVersion: Int? = nil,
        captureAnalysisAsset: MeetingAudioAsset? = nil,
        playbackArchiveAsset: MeetingAudioAsset? = nil,
        clockMapping: MeetingAudioClockMapping? = nil
    ) {
        self.id = id; self.sequence = sequence; self.relativeFilePath = relativeFilePath
        self.presentationStart = presentationStart; self.presentationEnd = presentationEnd
        self.discontinuities = discontinuities; self.sha256 = sha256; self.byteCount = byteCount
        self.finalizationState = finalizationState; self.audioSchemaVersion = audioSchemaVersion
        self.captureAnalysisAsset = captureAnalysisAsset; self.playbackArchiveAsset = playbackArchiveAsset
        self.clockMapping = clockMapping
    }

    private enum CodingKeys: String, CodingKey {
        case id, sequence, relativeFilePath, presentationStart, presentationEnd, discontinuities
        case sha256, byteCount, finalizationState, audioSchemaVersion, captureAnalysisAsset, playbackArchiveAsset, clockMapping
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(MeetingAudioChunkID.self, forKey: .id)
        self.sequence = try c.decode(Int.self, forKey: .sequence)
        self.relativeFilePath = try c.decode(String.self, forKey: .relativeFilePath)
        self.presentationStart = try c.decode(MeetingMediaTime.self, forKey: .presentationStart)
        self.presentationEnd = try c.decode(MeetingMediaTime.self, forKey: .presentationEnd)
        self.discontinuities = try c.decode([MeetingAudioDiscontinuity].self, forKey: .discontinuities)
        self.sha256 = try c.decode(String.self, forKey: .sha256)
        self.byteCount = try c.decode(Int64.self, forKey: .byteCount)
        self.finalizationState = try c.decode(MeetingAudioChunkFinalizationState.self, forKey: .finalizationState)
        self.audioSchemaVersion = try c.decodeIfPresent(Int.self, forKey: .audioSchemaVersion)
        self.captureAnalysisAsset = try c.decodeIfPresent(MeetingAudioAsset.self, forKey: .captureAnalysisAsset)
        self.playbackArchiveAsset = try c.decodeIfPresent(MeetingAudioAsset.self, forKey: .playbackArchiveAsset)
        self.clockMapping = try c.decodeIfPresent(MeetingAudioClockMapping.self, forKey: .clockMapping)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(self.id, forKey: .id); try c.encode(self.sequence, forKey: .sequence)
        try c.encode(self.relativeFilePath, forKey: .relativeFilePath)
        try c.encode(self.presentationStart, forKey: .presentationStart); try c.encode(self.presentationEnd, forKey: .presentationEnd)
        try c.encode(self.discontinuities, forKey: .discontinuities); try c.encode(self.sha256, forKey: .sha256)
        try c.encode(self.byteCount, forKey: .byteCount); try c.encode(self.finalizationState, forKey: .finalizationState)
        try c.encodeIfPresent(self.audioSchemaVersion, forKey: .audioSchemaVersion)
        try c.encodeIfPresent(self.captureAnalysisAsset, forKey: .captureAnalysisAsset)
        try c.encodeIfPresent(self.playbackArchiveAsset, forKey: .playbackArchiveAsset)
        try c.encodeIfPresent(self.clockMapping, forKey: .clockMapping)
    }

    func assetValidationIssues() -> [MeetingAudioAssetValidationIssue] {
        var issues: [MeetingAudioAssetValidationIssue] = []
        if let captureAnalysisAsset {
            issues.append(contentsOf: captureAnalysisAsset.validationIssues())
            if captureAnalysisAsset.role != .captureAnalysis {
                issues.append(.encodingRoleContradiction)
            }
        }
        if let playbackArchiveAsset {
            issues.append(contentsOf: playbackArchiveAsset.validationIssues())
            if playbackArchiveAsset.role != .playbackArchive {
                issues.append(.encodingRoleContradiction)
            }
        }
        return issues
    }

    /// The verified AAC copy that has taken the place of the captured file. The capture's own size and
    /// hash stay recorded beside it: saved results are bound to them.
    var compactAudio: MeetingAudioAsset? {
        guard self.finalizationState == .finalized, let capture = self.captureAnalysisAsset, capture.presence == .evicted,
              let copy = self.playbackArchiveAsset, copy.role == .playbackArchive, copy.encoding == .aacLCM4AV1,
              copy.presence == .ready, copy.validationIssues().isEmpty,
              let source = capture.sha256, copy.sourceAssetSHA256 == source, copy.frameCount == capture.frameCount,
              copy.sampleRate == capture.sampleRate, copy.channelCount == capture.channelCount else { return nil }
        return copy
    }

    var storedRelativeFilePath: String { self.compactAudio?.relativeFilePath ?? self.relativeFilePath }

    func fileURL(relativeTo sessionDirectory: URL) -> URL {
        sessionDirectory.appendingPathComponent(self.storedRelativeFilePath, isDirectory: false)
    }
}

nonisolated struct MeetingTrackHealth: Codable, Equatable {
    var status: MeetingTrackHealthStatus
    var lastPresentationTime: MeetingMediaTime?
    var lastSampleAt: Date?
    var level: Float
    var droppedSampleCount: Int
    var detail: String?
    /// Seconds of continuous below-threshold audio, derived from PTS durations. Optional so
    /// pre-Phase-1c persisted manifests still decode.
    var silentForSeconds: Double? = nil

    static let waiting = Self(
        status: .waiting,
        lastPresentationTime: nil,
        lastSampleAt: nil,
        level: 0,
        droppedSampleCount: 0,
        detail: nil
    )
}

nonisolated enum MeetingAudioTrackCaptureMethod: String, Codable {
    case screenCaptureKit
    case avCaptureSession
    case audioEngine
    case voiceProcessing
}

/// Whether microphone audio from a capture era is safe to use as speech evidence.
/// This is deliberately independent of speaker identity or microphone ownership.
nonisolated enum MeetingMicrophoneEchoProtection: String, Codable {
    case voiceProcessed
    case acousticallyClosed
    /// Microphone PCM processed by the pinned WebRTC AEC3 bridge after clock attestation and
    /// warm-up. This is software provenance, not a claim that the physical route is closed.
    case softwareEchoCancelled
    /// Valid captured microphone audio retained for transcription when echo filtering cannot run.
    /// This explicitly reports possible playback leakage; it never claims echo was removed.
    case unfiltered
    /// Pre-v9 audio that was historically transcribed without route evidence. It remains eligible
    /// for backward compatibility, but must never be rewritten as positively verified protection.
    case legacyUnclassified
    case unprotected

    var admitsTranscript: Bool {
        self != .unprotected
    }

    var transcriptWarning: String? {
        self == .unfiltered ? "Echo filtering is unavailable. Your microphone is still transcribed, but may include speaker audio." : nil
    }
}

nonisolated struct MeetingAECProvenance: Codable, Equatable {
    var upstreamRevision: String
    var bridgeConfigurationID: String
    var sampleRateHz: Int
    var frameDurationMilliseconds: Int
}

nonisolated struct MeetingClockDriftRecord: Codable, Equatable {
    var cumulativeAbsorbedSeconds: Double
    var elapsedValidHostSeconds: Double
    var eligible: Bool
}

/// Provenance for one contiguous span of a track's capture. Absence of `captureEras` means single-era legacy.
nonisolated struct MeetingCaptureEra: Codable, Equatable {
    var method: MeetingAudioTrackCaptureMethod
    var deviceUID: String?
    var deviceName: String?
    var roleAtElection: MeetingMicrophoneRole
    var echoProtection: MeetingMicrophoneEchoProtection = .unprotected
    var startSeconds: Double
    var settledConfig: MeetingMicrophoneSettledConfig? = nil
    var clockDrift: MeetingClockDriftRecord? = nil
    var aecProvenance: MeetingAECProvenance? = nil

    private enum CodingKeys: String, CodingKey {
        case method, deviceUID, deviceName, roleAtElection, echoProtection
        case startSeconds, settledConfig, clockDrift, aecProvenance
    }

    init(
        method: MeetingAudioTrackCaptureMethod,
        deviceUID: String?,
        deviceName: String?,
        roleAtElection: MeetingMicrophoneRole,
        echoProtection: MeetingMicrophoneEchoProtection = .unprotected,
        startSeconds: Double,
        settledConfig: MeetingMicrophoneSettledConfig? = nil,
        clockDrift: MeetingClockDriftRecord? = nil,
        aecProvenance: MeetingAECProvenance? = nil
    ) {
        self.method = method
        self.deviceUID = deviceUID
        self.deviceName = deviceName
        self.roleAtElection = roleAtElection
        self.echoProtection = echoProtection
        self.startSeconds = startSeconds
        self.settledConfig = settledConfig
        self.clockDrift = clockDrift
        self.aecProvenance = aecProvenance
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.method = try container.decode(MeetingAudioTrackCaptureMethod.self, forKey: .method)
        self.deviceUID = try container.decodeIfPresent(String.self, forKey: .deviceUID)
        self.deviceName = try container.decodeIfPresent(String.self, forKey: .deviceName)
        self.roleAtElection = try container.decodeIfPresent(MeetingMicrophoneRole.self, forKey: .roleAtElection) ?? .unknown
        let rawProtection = try container.decodeIfPresent(String.self, forKey: .echoProtection)
        if let rawProtection {
            self.echoProtection = MeetingMicrophoneEchoProtection(rawValue: rawProtection) ?? .unprotected
        } else {
            // Version-8 manifests predate echo-admission metadata and were already eligible for
            // transcription. Preserve eligibility without laundering unknown provenance into a
            // positive closed-route assertion when the manifest is written again.
            self.echoProtection = self.method == .voiceProcessing ? .voiceProcessed : .legacyUnclassified
        }
        self.startSeconds = try container.decode(Double.self, forKey: .startSeconds)
        self.settledConfig = try container.decodeIfPresent(MeetingMicrophoneSettledConfig.self, forKey: .settledConfig)
        self.clockDrift = try container.decodeIfPresent(MeetingClockDriftRecord.self, forKey: .clockDrift)
        self.aecProvenance = try container.decodeIfPresent(MeetingAECProvenance.self, forKey: .aecProvenance)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(self.method, forKey: .method)
        try container.encodeIfPresent(self.deviceUID, forKey: .deviceUID)
        try container.encodeIfPresent(self.deviceName, forKey: .deviceName)
        try container.encode(self.roleAtElection, forKey: .roleAtElection)
        try container.encode(self.echoProtection, forKey: .echoProtection)
        try container.encode(self.startSeconds, forKey: .startSeconds)
        try container.encodeIfPresent(self.settledConfig, forKey: .settledConfig)
        try container.encodeIfPresent(self.clockDrift, forKey: .clockDrift)
        try container.encodeIfPresent(self.aecProvenance, forKey: .aecProvenance)
    }
}

/// Consumes and discards one malformed `captureEras` array element.
private struct MeetingCaptureEraSkippedElement: Decodable {}

/// Applied ONLY to emitted turn boundaries, never to raw `chunkOffset`. `k = 1 + cumulative/elapsed`:
/// for a fast mic `cumulativeAbsorbedSeconds` is negative, so `k < 1` compresses the timeline.
nonisolated enum MeetingMicrophoneDeDrift {
    static let materialityThresholdSeconds: Double = 0.005
    static let maxAbsolutePPM: Double = 100

    /// Era-scoped: applies the era's own drift record within its span; `era.startSeconds` must already be origin-relative.
    static func correct(_ t: Double, era: MeetingCaptureEra, eraEndRelative: Double?) -> Double {
        guard era.method == .voiceProcessing,
              let drift = era.clockDrift, drift.eligible,
              drift.elapsedValidHostSeconds > 0
        else { return t }
        let eraStartRelative = era.startSeconds
        guard t >= eraStartRelative, eraEndRelative.map({ t < $0 }) ?? true else { return t }
        let fraction = drift.cumulativeAbsorbedSeconds / drift.elapsedValidHostSeconds
        guard abs(drift.cumulativeAbsorbedSeconds) > Self.materialityThresholdSeconds,
              abs(fraction) * 1_000_000 < Self.maxAbsolutePPM
        else { return t }
        return eraStartRelative + (t - eraStartRelative) * (1 + fraction)
    }
}

nonisolated struct MeetingAudioTrack: Identifiable, Equatable {
    var id: MeetingAudioTrackID
    var kind: MeetingAudioTrackKind
    var sourceIdentifier: String
    var sourceDisplayName: String
    var format: MeetingAudioFormat?
    var timebase: MeetingTimebaseMetadata
    var health: MeetingTrackHealth
    var chunks: [MeetingAudioChunk]
    var captureMethod: MeetingAudioTrackCaptureMethod?
    var voiceProcessingConfig: MeetingMicrophoneSettledConfig?
    var clockDrift: MeetingClockDriftRecord?
    // Ordered. PERSISTED startSeconds mixes domains: index 0 stores 0, eras 1+ store raw PTS
    // seconds — readers must go through the pipeline's microphoneEras(for:origin:), which
    // normalizes to origin-relative. Absence means single-era legacy.
    // nil means unavailable; an empty result means available with no values.
    // swiftlint:disable:next discouraged_optional_collection
    var captureEras: [MeetingCaptureEra]?

    init(
        id: MeetingAudioTrackID,
        kind: MeetingAudioTrackKind,
        sourceIdentifier: String,
        sourceDisplayName: String,
        format: MeetingAudioFormat?,
        timebase: MeetingTimebaseMetadata,
        health: MeetingTrackHealth,
        chunks: [MeetingAudioChunk],
        captureMethod: MeetingAudioTrackCaptureMethod? = nil,
        voiceProcessingConfig: MeetingMicrophoneSettledConfig? = nil,
        clockDrift: MeetingClockDriftRecord? = nil,
        // nil means unavailable; an empty result means available with no values.
        // swiftlint:disable:next discouraged_optional_collection
        captureEras: [MeetingCaptureEra]? = nil
    ) {
        self.id = id
        self.kind = kind
        self.sourceIdentifier = sourceIdentifier
        self.sourceDisplayName = sourceDisplayName
        self.format = format
        self.timebase = timebase
        self.health = health
        self.chunks = chunks
        self.captureMethod = captureMethod
        self.voiceProcessingConfig = voiceProcessingConfig
        self.clockDrift = clockDrift
        self.captureEras = captureEras
    }
}

extension MeetingAudioTrack: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, kind, sourceIdentifier, sourceDisplayName, format, timebase, health, chunks
        case captureMethod, voiceProcessingConfig, clockDrift, captureEras
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(MeetingAudioTrackID.self, forKey: .id)
        self.kind = try container.decode(MeetingAudioTrackKind.self, forKey: .kind)
        self.sourceIdentifier = try container.decode(String.self, forKey: .sourceIdentifier)
        self.sourceDisplayName = try container.decode(String.self, forKey: .sourceDisplayName)
        self.format = try container.decodeIfPresent(MeetingAudioFormat.self, forKey: .format)
        self.timebase = try container.decode(MeetingTimebaseMetadata.self, forKey: .timebase)
        self.health = try container.decode(MeetingTrackHealth.self, forKey: .health)
        self.chunks = try container.decode([MeetingAudioChunk].self, forKey: .chunks)
        // Tolerant: an unrecognized raw value decodes to nil instead of failing the whole session.
        let captureMethodRaw = try container.decodeIfPresent(String.self, forKey: .captureMethod)
        self.captureMethod = captureMethodRaw.flatMap(MeetingAudioTrackCaptureMethod.init(rawValue:))
        self.voiceProcessingConfig = try container.decodeIfPresent(MeetingMicrophoneSettledConfig.self, forKey: .voiceProcessingConfig)
        self.clockDrift = try container.decodeIfPresent(MeetingClockDriftRecord.self, forKey: .clockDrift)
        self.captureEras = try Self.decodeTolerantCaptureEras(container: container, key: .captureEras)
    }

    /// An unrecognized era `method` skips that era rather than failing the whole session decode.
    private static func decodeTolerantCaptureEras(
        container: KeyedDecodingContainer<CodingKeys>,
        key: CodingKeys
        // nil means unavailable; an empty result means available with no values.
        // swiftlint:disable:next discouraged_optional_collection
    ) throws -> [MeetingCaptureEra]? {
        guard container.contains(key) else { return nil }
        var unkeyed = try container.nestedUnkeyedContainer(forKey: key)
        var eras: [MeetingCaptureEra] = []
        var encounteredMalformedEra = false
        while !unkeyed.isAtEnd {
            if let era = try? unkeyed.decode(MeetingCaptureEra.self) {
                eras.append(era)
            } else {
                encounteredMalformedEra = true
                _ = try? unkeyed.decode(MeetingCaptureEraSkippedElement.self)
            }
        }
        if encounteredMalformedEra {
            // Skipping an unknown middle era would let a neighbouring protected era extend across
            // an interval whose safety is unknowable. Fail closed for the complete legacy track.
            return [MeetingCaptureEra(
                method: .avCaptureSession,
                deviceUID: nil,
                deviceName: nil,
                roleAtElection: .unknown,
                echoProtection: .unprotected,
                startSeconds: 0
            )]
        }
        return eras
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(self.id, forKey: .id)
        try container.encode(self.kind, forKey: .kind)
        try container.encode(self.sourceIdentifier, forKey: .sourceIdentifier)
        try container.encode(self.sourceDisplayName, forKey: .sourceDisplayName)
        try container.encodeIfPresent(self.format, forKey: .format)
        try container.encode(self.timebase, forKey: .timebase)
        try container.encode(self.health, forKey: .health)
        try container.encode(self.chunks, forKey: .chunks)
        try container.encodeIfPresent(self.captureMethod, forKey: .captureMethod)
        try container.encodeIfPresent(self.voiceProcessingConfig, forKey: .voiceProcessingConfig)
        try container.encodeIfPresent(self.clockDrift, forKey: .clockDrift)
        try container.encodeIfPresent(self.captureEras, forKey: .captureEras)
    }
}

nonisolated struct MeetingSessionEvent: Codable, Identifiable, Equatable {
    var id: UUID
    var occurredAt: Date
    var kind: MeetingInterruptionKind
    var trackID: MeetingAudioTrackID?
    var detail: String?
}

nonisolated enum MeetingFailureOperation: String, Sendable {
    case start
    case startConfiguration = "start_configuration"
    case stop
    case retry
    case processing
    case save
    case unexpectedStop = "unexpected_stop"
    case microphoneToggle = "microphone_toggle"
}

nonisolated enum MeetingRecordingStopKind: String, Sendable {
    case stopped
    case stopFailed = "stop_failed"
    case unexpected
}

nonisolated enum MeetingProcessingOutcome: String, Sendable {
    case completed
    case failed
    case cancelled
    case partial
    case superseded
}

nonisolated enum MeetingProcessingTrigger: String, Sendable {
    case afterRecording = "after_recording"
    case retry
}

nonisolated enum MeetingCallMuteObservation: String, Sendable {
    case off
    case notBound = "not_bound"
    case bound
}

nonisolated struct MeetingRecordingFacts: Equatable, Sendable {
    var communicationModuleID: String?
    var mode: MeetingCaptureMode
    var duration: TimeInterval?

    init(communicationModuleID: String?, mode: MeetingCaptureMode, duration: TimeInterval?) {
        self.communicationModuleID = communicationModuleID
        self.mode = mode
        self.duration = duration
    }

    init(_ session: MeetingSession) {
        self.init(
            communicationModuleID: session.communicationModuleID,
            mode: session.mode,
            duration: session.endedAt.map { $0.timeIntervalSince(session.startedAt) }
        )
    }
}

nonisolated struct MeetingRecordingMuteFacts: Equatable, Sendable {
    var followsCallMicrophone = false
    var observation = MeetingCallMuteObservation.off
    var callMuteSeen = false
    var manualMuteUsed = false
}

nonisolated enum MeetingActivityReport: Equatable, Sendable {
    case recordingFinished(MeetingRecordingFacts, stop: MeetingRecordingStopKind, mute: MeetingRecordingMuteFacts)
    case processingFinished(
        MeetingRecordingFacts,
        outcome: MeetingProcessingOutcome,
        stage: MeetingProcessingStage,
        trigger: MeetingProcessingTrigger
    )
}

nonisolated struct MeetingSessionFailure: Codable, Identifiable, Equatable {
    var id: UUID
    var occurredAt: Date
    var domain: MeetingFailureDomain
    var code: String
    var message: String
    var recoverable: Bool

    static func code(for error: Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain).\(nsError.code)"
    }

    /// NSError domains and custom mirrors can be provided by the caller. Keep only
    /// system domains or the actual Swift error type, never an arbitrary domain.
    static func diagnosticCode(for error: Error) -> String {
        let domain = (error as NSError).domain
        let safeDomain: String
        switch domain {
        case NSURLErrorDomain, NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain, NSMachErrorDomain:
            safeDomain = domain
        default:
            safeDomain = domain == String(reflecting: type(of: error)) ? domain : "other"
        }
        return "\(safeDomain).\(Self.diagnosticCaseCode(for: error))"
    }

    static func diagnosticCaseCode(for error: Error) -> String {
        let code = String((error as NSError).code)
        let errorType = type(of: error)
        guard !(errorType is CustomReflectable.Type) else { return code }
        let mirror = Mirror(reflecting: error)
        // Payloads can carry user-visible text, so only the case label is logged.
        guard mirror.displayStyle == .enum,
              !(errorType is CustomStringConvertible.Type), !(errorType is CustomDebugStringConvertible.Type)
        else { return code }
        return mirror.children.first.map { $0.label ?? code } ?? String(describing: error)
    }
}

nonisolated struct MeetingIdentityCandidate: Codable, Identifiable, Equatable {
    var id: UUID
    var displayName: String
    var source: String
    var rejected: Bool
    var confirmedAt: Date?
}

nonisolated struct MeetingSessionSpeaker: Codable, Identifiable, Equatable {
    /// Product identities are lightweight metadata, independent of bounded voice embeddings.
    static let maximumParticipants = 4096
    var id: SessionSpeakerID
    var displayName: String
    var diarizationClusterID: String?
    // Optional keeps older session manifests decodable after this additive field.
    // swiftlint:disable:next discouraged_optional_collection
    var diarizationEmbedding: [Float]? = nil
    var diarizationEmbeddingObservationCount: Int? = nil
    var diarizationQuality: Float? = nil
    var trackKind: MeetingAudioTrackKind
    var isLocalUser: Bool
    var identityCandidates: [MeetingIdentityCandidate]
    /// Set when this speaker was merged into another; the speaker is kept (not removed) so
    /// embedding/cluster provenance survives for M3. Optional keeps older manifests decodable.
    var mergedIntoSpeakerID: SessionSpeakerID? = nil
    /// Reserved identity number, retained after a manual alias or owner change. Zero marks
    /// an owner confirmed before anonymous publication. Nil preserves legacy aliases.
    var generatedParticipantNumber: Int? = nil
    /// Explicit user alias, independent of automatic owner recognition and generated labels.
    /// Nil retains the display convention of sessions saved before this provenance existed.
    var usesCustomDisplayName: Bool? = nil
    /// A named reading identity is not proof of an acoustic match. False is an explicit
    /// qualification receipt; nil preserves the meaning of older participant records.
    var identityIsProvisional: Bool? = nil

    /// Keep published numbers with their identities, including owners and merged records.
    /// New assembler placeholders can collide; repair them in stable admission order without
    /// recycling a known number. Names are never inspected to infer their origin.
    static func numberingGeneratedParticipants(
        _ speakers: [Self], speakerNameFormat: String
    ) -> [Self] {
        var reserved = Set(speakers.compactMap(\.generatedParticipantNumber).filter { $0 > 0 })
        var nextNumber = 1
        func reserveNextNumber() -> Int {
            while reserved.contains(nextNumber) { nextNumber += 1 }
            let number = nextNumber
            reserved.insert(number)
            return number
        }
        // Legacy aliases have no number provenance. Reserve an admission slot where possible
        // without inspecting their text or replacing a known positive number.
        var ordinal = 0
        for speaker in speakers {
            if speaker.isLocalUser, speaker.generatedParticipantNumber == 0 { continue }
            ordinal += 1
            if speaker.generatedParticipantNumber == nil {
                if !reserved.contains(ordinal) { reserved.insert(ordinal) }
                else { _ = reserveNextNumber() }
            }
        }
        var claimed = Set<Int>()
        return speakers.map { source in
            var speaker = source
            let originalNumber = speaker.generatedParticipantNumber
            let keepsNumber = originalNumber.map { $0 > 0 && claimed.insert($0).inserted } ?? false
            guard speaker.mergedIntoSpeakerID == nil, speaker.usesCustomDisplayName != true,
                  let originalNumber else { return speaker }
            if speaker.isLocalUser && originalNumber == 0 { return speaker }
            let number = keepsNumber ? originalNumber : reserveNextNumber()
            speaker.generatedParticipantNumber = number
            // Renumbering after an owner correction must preserve an assigned
            // name without treating an automatic match as a user-entered alias.
            let hasName = speaker.identityCandidates.contains { !$0.rejected && $0.displayName == speaker.displayName }
            if !speaker.isLocalUser, !hasName {
                speaker.displayName = String(format: speakerNameFormat, Int64(number))
            }
            return speaker
        }
    }
}

/// Legacy archive metadata, retained for decoding and qualified display only. New attempts
/// use MeetingTranscriptSpeakerAttribution and never execute the retired continuity pass.
nonisolated struct MeetingSpeakerAttributionInference: Codable, Equatable {
    enum Rule: String, Codable {
        case surroundingSpeaker
        case incomingSpeaker
    }

    let rule: Rule
    let originalState: MeetingTranscriptAttributionState?
    let originalOverlap: MeetingTranscriptOverlap
    let precedingSegmentID: MeetingTranscriptSegmentID
    let followingSegmentID: MeetingTranscriptSegmentID
}

/// Product references resolve identity separately from immutable backend-local tokens.
nonisolated struct MeetingTranscriptSpeakerReference: Codable, Equatable {
    let token: MeetingBackendSpeakerToken
    let speakerID: SessionSpeakerID?
}

/// A reading decision, never replacement acoustic evidence or separated ASR text.
/// Detailed supports and the complete frozen policy live once in the result sidecar.
nonisolated struct MeetingTranscriptSpeakerAttribution: Codable, Equatable {
    let unitID: String
    let rawAssignment: MeetingBackendSpeakerAssignment
    let selectedToken: MeetingBackendSpeakerToken?
    let selectedSpeakerID: SessionSpeakerID?
    let candidates: [MeetingTranscriptSpeakerReference]
    let background: [MeetingTranscriptSpeakerReference]
    let relation: MeetingSpeakerAttributionRelation
    let rule: MeetingSpeakerAttributionRule
    let policyVersion: Int
    let policyFingerprint: String

    static func readingSummary(
        decision: MeetingSpeakerAttributionDecision, speakerIDs: [MeetingBackendSpeakerToken: SessionSpeakerID]
    ) -> Self? {
        let unresolvedIdentity = decision.selectedToken.map { speakerIDs[$0] == nil } ?? false
        let nativeChanged: Bool
        switch decision.rawAssignment {
        case let .assigned(token): nativeChanged = decision.selectedToken != token
        case .unassigned: nativeChanged = decision.selectedToken != nil
        case .ambiguous: nativeChanged = true
        }
        guard decision.rule.isHeuristic || decision.candidates.count > 1
            || decision.candidates.contains(where: \.isSuppressed) || nativeChanged || unresolvedIdentity
            || decision.relation == .conflict else { return nil }
        return Self(decision: decision, speakerIDs: speakerIDs)
    }

    init(decision: MeetingSpeakerAttributionDecision, speakerIDs: [MeetingBackendSpeakerToken: SessionSpeakerID]) {
        self.unitID = decision.unitID
        self.rawAssignment = decision.rawAssignment
        self.selectedToken = decision.selectedToken
        self.selectedSpeakerID = decision.selectedToken.flatMap { speakerIDs[$0] }
        self.candidates = decision.candidates.map { .init(token: $0.token, speakerID: speakerIDs[$0.token]) }
        self.background = decision.backgroundTokens.map { .init(token: $0, speakerID: speakerIDs[$0]) }
        self.relation = decision.relation
        self.rule = decision.rule
        self.policyVersion = decision.policyVersion
        self.policyFingerprint = decision.policyFingerprint
    }
}

/// Exact native boundaries mapped into meeting presentation seconds. UI media times can
/// round to milliseconds; subsequent attribution must use the unchanged native envelope.
nonisolated struct MeetingTranscriptNativeTiming: Codable, Equatable {
    let start: TimeInterval
    let end: TimeInterval
}

/// One row of a word correction. The expected text tells whether the row still reads as it did.
nonisolated struct MeetingTranscriptWordEdit: Equatable, Sendable {
    let segmentID: MeetingTranscriptSegmentID
    let expectedText: String
    let text: String
}

nonisolated struct MeetingTranscriptSegment: Codable, Identifiable, Equatable {
    var id: MeetingTranscriptSegmentID
    var start: MeetingMediaTime
    var end: MeetingMediaTime
    var sourceTrackID: MeetingAudioTrackID
    var speakerID: SessionSpeakerID?
    @ReadableText var text: String
    /// The initial ASR wording is retained when a user corrects this turn.
    var originalText: String? = nil
    /// The recognized wording of a turn where only words were corrected, by the dictionary or by the
    /// user. Unlike an edited turn it keeps its speaker evidence, so reading stays as it was. Empty when
    /// cleanup removed the wording but a correction still needs to be distinguished from recognition.
    /// Optional so existing archives decode.
    var heardText: String? = nil
    /// Durable manual provenance: privacy intentionally removes originalText, while automatic
    /// speaker patches also increment revision. Neither can erase this reading boundary.
    /// Optional so existing archives decode without inventing a correction history.
    var isUserTextEdited: Bool? = nil
    /// Explicit participant correction. Kept separate from text/privacy revisions and raw
    /// acoustic evidence so attribution rebuilding cannot reinterpret a manual selection.
    var isUserSpeakerAssigned: Bool? = nil
    var revision: Int
    var status: MeetingTranscriptStatus
    var overlap: MeetingTranscriptOverlap
    var completeness: MeetingTranscriptCompleteness
    /// Optional so pre-fix manifests still decode; a non-optional default would `keyNotFound`.
    var isLikelyEcho: Bool? = nil
    /// Optional so pre-fix manifests still decode; a non-optional default would `keyNotFound`.
    var attributionState: MeetingTranscriptAttributionState? = nil
    /// Additive and optional: older manifests and older readers retain their existing schema.
    var speakerAttributionInference: MeetingSpeakerAttributionInference? = nil
    /// Native precision is explicit; legacy segment envelopes remain utterances.
    var nativePrecision: MeetingTextUnitPrecision? = nil
    var nativeUnitID: String? = nil
    /// Initial acoustic token assignment, before contextual reading rules or manual identity edits.
    var nativeSpeakerAssignment: MeetingBackendSpeakerAssignment? = nil
    var nativeTiming: MeetingTranscriptNativeTiming? = nil
    var nativeWordTimingProvenance: ASRWordTimingProvenance? = nil
    var speakerAttribution: MeetingTranscriptSpeakerAttribution? = nil
    /// A stable reading identity while acoustic identity is unresolved. Native assignments,
    /// timing and attribution summaries remain evidence and are never rewritten to claim it.
    var speakerIdentityIsProvisional: Bool? = nil
    /// Privacy may replace real speech with a nonlexical mask. Preserve that admitted text
    /// without mistaking ordinary punctuation or invisible ASR output for speech.
    /// Optional so existing manifests retain their decoding and evidence.
    var containsPrivacyReplacement: Bool? = nil

    static func textContainsLexicalContent(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            guard !scalar.properties.isDefaultIgnorableCodePoint else { return false }
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber: return true
            default: return false
            }
        }
    }

    /// A corrected word is the same speech, also when it became a sign or left its row empty for a longer word before.
    var hasLexicalContent: Bool { self.heardText == "" || Self.textContainsLexicalContent(self.heardText ?? self.text) }

    var hasReadableContent: Bool {
        self.hasLexicalContent || (self.containsPrivacyReplacement == true && !self.text.isEmpty)
    }

    var isEcho: Bool {
        self.isLikelyEcho == true
    }

    /// A word correction may be applied to a manually rewritten paragraph. Its previous wording is then literal too.
    var readableHeardText: ReadableText? {
        self.heardText.map {
            self.isUserTextEdited == true || self.originalText != nil ? ReadableText(wrappedValue: $0) : ReadableText(saved: $0)
        }
    }

    /// Corrects words of the row and keeps the recognized wording for as long as it differs.
    mutating func correctWords(_ text: String) {
        guard text != self.text else { return }
        let heard = self.readableHeardText ?? self.$text
        let isHeard = heard.wrappedValue == text && !heard.saved.isEmpty
        self.$text = isHeard ? heard : ReadableText(wrappedValue: text)
        self.heardText = isHeard ? nil : heard.saved
    }

    /// Keep only the fact of a correction when a word became a sign or contains a literal recognition mark.
    mutating func forgetHeardText() {
        guard self.heardText != nil else { return }
        self.heardText = !Self.textContainsLexicalContent(self.text) || self.text.contains(UnknownLetters.mark) ? "" : nil
    }
}

private nonisolated extension MeetingTranscriptSegment {
    /// Use the synthesized keys so adding a segment field never requires a second list here.
    static func hasCorrection<Key>(in fields: KeyedDecodingContainer<Key>) throws -> Bool {
        let row = fields as? KeyedDecodingContainer<CodingKeys>
        return try row?.decodeIfPresent(Bool.self, forKey: .isUserTextEdited) == true
            || row?.decodeIfPresent(String.self, forKey: .originalText) != nil
            || row?.decodeIfPresent(String.self, forKey: .heardText) != nil
    }
}

/// The segment knows whether a mark came from recognition. The single string decoded by ReadableText alone cannot tell.
private nonisolated extension KeyedDecodingContainer {
    func decode(_: ReadableText.Type, forKey key: Key) throws -> ReadableText {
        let text = try self.decode(String.self, forKey: key)
        guard text.utf8.contains(UInt8(ascii: "<")), try !MeetingTranscriptSegment.hasCorrection(in: self) else {
            return ReadableText(wrappedValue: text)
        }
        return ReadableText(saved: text)
    }
}

/// Persisted product transcript timestamps are elapsed seconds from the meeting's presentation
/// origin. Optional on `MeetingSession` so legacy sessions and canonical sessions written before
/// the contract was explicit remain decodable and can be handled separately.
nonisolated enum MeetingTranscriptTimeDomain: String, Codable {
    case meetingRelative
}

nonisolated struct MeetingProcessingAttempt: Codable, Identifiable, Equatable {
    var id: UUID
    var startedAt: Date
    var completedAt: Date?
    var stage: MeetingProcessingStage
    var pipelineVersion: Int
    var asrProvider: String?
    var asrModel: String?
    var languageCode: String? = nil
    var asrArtifactFingerprint: String? = nil
    /// The language of a retained completed transcript while a replacement is pending.
    var retainedTranscriptLanguageCode: String? = nil
    var diarizationModel: String?
    var lastCompletedTrackID: MeetingAudioTrackID?
    var errorCode: String?
    /// Actual backend lineage for canonical attempts. Optional so attempts recorded before the
    /// backend abstraction existed decode unchanged; legacy attempts leave these nil.
    var backendID: String? = nil
    var backendVersion: String? = nil
}

nonisolated struct MeetingRetentionState: Codable, Equatable {
    var audioDeletedAt: Date?
    var meetingDeletedAt: Date?
    var retainAudioUntil: Date?
    /// Set when the recording starts: its sound is kept compact once the transcript is ready.
    /// Nil for a recording made before that, which stays as it was captured.
    var compactsAudio: Bool? = nil
}

/// Applied retroactively from the CURRENT global setting — deliberate: there is no per-session
/// retention snapshot, so changing the setting re-evaluates every session's deadline immediately.
nonisolated enum MeetingAudioRetentionPolicy: String, Codable, CaseIterable {
    case afterTranscription
    case days7
    case days30
    case never

    var displayName: String {
        switch self {
        case .afterTranscription: return "After transcription"
        case .days7: return "7 days"
        case .days30: return "30 days"
        case .never: return "Forever"
        }
    }

    var retentionDays: Int? {
        switch self {
        case .days7: return 7
        case .days30: return 30
        case .afterTranscription, .never: return nil
        }
    }

    /// A dated policy can expire audio saved for an incomplete transcript even
    /// when the old policy kept it for a retry after transcription.
    func requiresConfirmation(to newValue: Self) -> Bool {
        guard self != newValue, newValue != .never else { return false }
        if let current = self.retentionDays, let proposed = newValue.retentionDays {
            return proposed < current
        }
        return true
    }

    var changeConfirmationTitle: String {
        AppLocalization.format("Apply “%@” to saved audio?", AppLocalization.text(self.displayName))
    }

    var changeConfirmationMessage: String {
        if self == .afterTranscription {
            return AppLocalization.text("This may permanently delete audio from earlier recordings right away. Transcripts will be kept.")
        }
        return AppLocalization.text("Audio older than this limit may be deleted immediately, even if the transcript is incomplete. This cannot be undone. Transcripts will be kept.")
    }

    func deadline(endedAt: Date?, startedAt: Date) -> Date? {
        let completedAt = endedAt ?? startedAt
        if self == .afterTranscription { return completedAt }
        guard let retentionDays else { return nil }
        return Calendar.current.date(byAdding: .day, value: retentionDays, to: completedAt)
    }

    /// Informational display value only; sweep deadlines always come from `deadline(endedAt:startedAt:)`.
    func retainUntil(startedAt: Date) -> Date? {
        guard let retentionDays else { return nil }
        return Calendar.current.date(byAdding: .day, value: retentionDays, to: startedAt)
    }
}

/// Captured once at the meeting's start. Addresses come from the system geocoder,
/// keyed by interface language; they are never passed through the UI string catalog.
nonisolated struct MeetingLocation: Codable, Equatable {
    var latitude: Double
    var longitude: Double
    var horizontalAccuracy: Double
    var capturedAt: Date
    var addresses: [String: String]
    /// Interface languages whose address was found after the recording. Nil for what its start saved.
    var laterAddressLanguages: [String]? = nil

    /// False when the address is empty or the language already has one.
    mutating func addLaterAddress(_ address: String, for language: PichiInterfaceLanguage) -> Bool {
        guard self.address(for: language) == nil,
              !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        self.addresses[language.rawValue] = address
        self.laterAddressLanguages = (self.laterAddressLanguages ?? []) + [language.rawValue]
        return true
    }

    /// The place as the recording's start saved it: an address found later is no edit of the recording.
    var asRecorded: MeetingLocation {
        var place = self
        for language in self.laterAddressLanguages ?? [] { place.addresses[language] = nil }
        place.laterAddressLanguages = nil
        return place
    }

    func address(for language: PichiInterfaceLanguage) -> String? {
        let value = self.addresses[language.rawValue] ?? self.addresses[language.languageCode]
        return value.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }
}

@MainActor
protocol MeetingLocationResolving: AnyObject {
    /// Whether a lookup can run without asking the person for access first.
    var hasLocationAccess: Bool { get }
    func locate(startedAt: Date, languages: [PichiInterfaceLanguage]) async -> MeetingLocation?
    /// The same lookup, reporting the position as soon as it is accepted and again with each
    /// address, so that a Stop while an address is awaited does not lose it.
    func locate(startedAt: Date, languages: [PichiInterfaceLanguage],
                progress: @escaping @MainActor (MeetingLocation) -> Void) async -> MeetingLocation?
}

extension MeetingLocationResolving {
    var hasLocationAccess: Bool { true }

    func locate(startedAt: Date, languages: [PichiInterfaceLanguage],
                progress: @escaping @MainActor (MeetingLocation) -> Void) async -> MeetingLocation? {
        await self.locate(startedAt: startedAt, languages: languages)
    }
}

nonisolated extension MeetingSessionSpeaker {
    /// The saved owner marker in the reader's language; every other name stays as it was saved or typed.
    func shownName(language: PichiInterfaceLanguage, bundle: Bundle = .main) -> String {
        self.isLocalUser && self.usesCustomDisplayName != true
            ? AppLocalization.text("You", language: language, bundle: bundle) : self.displayName
    }
}

/// A speaker editor draft. Nothing is persisted until names and merges are saved together.
nonisolated struct MeetingSpeakerEdits: Equatable {
    var names: [SessionSpeakerID: String]
    var merges: [SessionSpeakerID: SessionSpeakerID] = [:]

    mutating func setMerge(source: SessionSpeakerID, into target: SessionSpeakerID?) {
        self.merges[source] = target
        guard let target else { return }
        // Keep selections direct when the destination itself is subsequently merged.
        for id in self.merges.keys where self.merges[id] == source {
            self.merges[id] = target
        }
    }

    func resolvedMerges() throws -> [SessionSpeakerID: SessionSpeakerID] {
        var resolved: [SessionSpeakerID: SessionSpeakerID] = [:]
        for source in self.merges.keys {
            var visited: Set<SessionSpeakerID> = [source]
            var target = source
            while let next = self.merges[target] {
                guard visited.insert(next).inserted else { throw MeetingDomainError.cannotMergeSpeakers }
                target = next
            }
            resolved[source] = target
        }
        return resolved
    }
}

/// New text for one stored word or line, valid only for the revision its reader saw.
nonisolated struct MeetingTranscriptTextEdit: Equatable, Sendable {
    let segmentID: MeetingTranscriptSegmentID
    let text: String
    let expectedRevision: Int
}

/// Durable local ownership schema. This is persisted source metadata, not an account manager.
/// Optional identity fields distinguish legacy guest data from a verified account admission.
nonisolated struct MeetingProfileOwnership: Codable, Equatable {
    let profileID: String
    var legacyOrigin: String? = nil
    let issuer: String?
    let subject: String?
    let internalUserID: String?
    let organizationID: String?
    let workspaceID: String?

    static let guest = Self(profileID: "guest", issuer: nil, subject: nil,
        internalUserID: nil, organizationID: nil, workspaceID: nil)

    /// Schema-1 ownerless records are legacy guest data, never an account admission.
    func matchesPersistedOwner(_ owner: Self?) -> Bool {
        owner == self || (owner == nil && self == .guest)
    }
}

/// An automatic title is presentation metadata, never transcript or participant evidence.
/// The old title is retained in the same manifest and under the same encryption policy.
nonisolated struct MeetingAutomaticTitle: Codable, Equatable {
    /// This persisted presentation version is independent of the session schema.
    static let supportedAlgorithmVersion = "universal-strict-safety-v1"
    let algorithmVersion: String
    let candidateID: String
    /// An internal catalog key generated by the engine, never transcript or custom-title data.
    let localizationKey: String
    let previousTitle: String
    let previousDefaultTitleBase: String?
    /// Dominant transcript language frozen at generation, independent of interface language.
    /// Nil is the backward-compatible representation of an earlier title artifact.
    let languageCode: String?

    init(algorithmVersion: String, candidateID: String, localizationKey: String,
         previousTitle: String, previousDefaultTitleBase: String?, languageCode: String? = nil) {
        self.algorithmVersion = algorithmVersion
        self.candidateID = candidateID
        self.localizationKey = localizationKey
        self.previousTitle = previousTitle
        self.previousDefaultTitleBase = previousDefaultTitleBase
        self.languageCode = languageCode
    }
}

/// Pichi: what a list of meetings needs from a transcript it does not hold. A meeting that carries this instead of its
/// words cannot be written anywhere, because coding it always fails: the whole transcript on the disk would be lost.
nonisolated struct MeetingTranscriptDigest: Codable, Equatable, Sendable {
    /// Stands between two segments, so a search never finds words across them. Nobody types it.
    static let separator = "\u{1E}"

    let segmentCount: Int
    /// Anything to copy or export: a segment that is not an echo.
    let hasText: Bool
    /// The words a search looks at.
    let text: String
    /// As the segments name them, before merged speakers are followed.
    let heardSpeakerIDs: Set<SessionSpeakerID>

    init(_ segments: [MeetingTranscriptSegment]) {
        // Each word can carry a full set of timing and speaker evidence. Keep only what the list needs.
        var text = "", heard = Set<SessionSpeakerID>(), hasText = false
        for segment in segments where !segment.isEcho {
            // A correction can leave an empty row. It still separates its neighbours in a search.
            if hasText { text.append(Self.separator) }
            text.append(segment.text)
            hasText = true
            if let id = segment.speakerID, !heard.contains(id), segment.hasReadableContent { heard.insert(id) }
        }
        self.segmentCount = segments.count
        self.hasText = hasText
        self.text = text
        self.heardSpeakerIDs = heard
    }

    init(from _: any Decoder) throws { throw MeetingDomainError.transcriptNotLoaded }
    func encode(to _: any Encoder) throws { throw MeetingDomainError.transcriptNotLoaded }
}

nonisolated struct MeetingSession: Codable, Identifiable, Equatable {
    static let currentSchemaVersion = 1

    /// Computer audio and microphone-only sessions both have no captured application.
    /// Ready to show: the app keeps its own name, the other sources are interface words.
    var captureSourceName: String {
        if let name = self.capturedApplication?.displayName { return name }
        return AppLocalization.text(self.mode == .systemAudio ? "Computer audio" : self.audioSourceDisplayName)
    }

    var schemaVersion: Int
    var id: MeetingSessionID
    /// One local, self-contained screen movie. Its optional sound is inside the MOV.
    /// No reusable screen selection, microphone identity or external path is persisted.
    var isScreenRecording: Bool? = nil
    /// Nil only for legacy unowned guest history. Cloud consent is a separate N5 policy.
    var profileOwnership: MeetingProfileOwnership? = nil
    var title: String
    /// Present only for automatically named recordings; cleared when the user renames one.
    var defaultTitleBase: String? = nil
    /// Optional so existing schema-1 recordings retain their original decoding contract.
    var automaticTitle: MeetingAutomaticTitle? = nil
    /// Optional for schema-1 history. A previous recording's location is never inferred.
    var location: MeetingLocation? = nil
    /// The place and the reference the app that started the recording gave (`MeetingCaptureConfiguration`).
    var locationName: String? = nil
    var externalID: String? = nil
    /// Set when Pichi ended the recording itself: that app had given no sign for this many seconds.
    var expiredKeepAliveSeconds: Int? = nil
    var communicationModuleID: String? = nil
    var languageCode: String
    var mode: MeetingCaptureMode
    var platform: MeetingPlatformProfile?
    var capturedApplication: MeetingApplicationIdentity?
    var applicationAudioScope: MeetingApplicationAudioScope? = nil
    var selectedMicrophone: MeetingMicrophoneIdentity
    var startedAt: Date
    var endedAt: Date?
    var timebase: MeetingTimebaseMetadata
    var state: MeetingSessionState
    var events: [MeetingSessionEvent]
    var failures: [MeetingSessionFailure]
    var audioTracks: [MeetingAudioTrack]
    var speakers: [MeetingSessionSpeaker]
    var transcriptSegments: [MeetingTranscriptSegment]
    // Audio intervals intentionally excluded from the transcript. Optional for schema-1 sessions.
    // nil means unavailable; an empty result means available with no values.
    // swiftlint:disable:next discouraged_optional_collection
    var transcriptCoverageGaps: [MeetingTranscriptCoverageGap]? = nil
    /// Verified reference to the canonical attempt's durable result sidecar inside this session's
    /// directory. Optional and backward compatible: sessions written before canonical publication
    /// decode `nil`. Retention and deletion follow the session directory itself.
    var resultSidecarReference: MeetingResultSidecarReference? = nil
    /// Canonical transcript completeness. `nil` for older and legacy sessions whose existing
    /// completeness semantics remain unchanged.
    var transcriptIsComplete: Bool? = nil
    var postProcessing: MeetingPostProcessingArtifact? = nil
    /// Backend selected at capture start, used by the first processing attempt. Older sessions have no pin.
    var recordingBackendID: String? = nil
    var recordingASRModel: String? = nil
    var recordingASRArtifactFingerprint: String? = nil
    /// Immutable privacy/attribution policy captured when the meeting begins.
    var audioStorageMode: MeetingAudioStorageMode? = nil
    /// Only true for recordings that opt into masking before audio reaches storage.
    var maskSavedVoices: Bool? = nil
    var speakerLabelsEnabled: Bool? = nil
    var speakerProcessingMode: MeetingSpeakerProcessingMode? = nil
    var piiRedactionEnabled: Bool? = nil
    /// New protected captures persist local transcript data as ciphertext.
    var requiresEncryptedPersistence: Bool? = nil
    /// Device guest meetings are shared local history, including encrypted-at-rest recordings.
    /// Account-protected captures retain their existing local display/export restrictions.
    var isLocalContentConcealed: Bool {
        self.requiresEncryptedPersistence == true && self.profileOwnership != MeetingProfileOwnership.guest
    }
    /// Explicit for canonical sessions published after the timeline-domain fix. A nil value on a
    /// canonical session with a result sidecar identifies the one-time absolute-host-time migration.
    var transcriptTimeDomain: MeetingTranscriptTimeDomain? = nil
    /// Explicit clock basis for new source-streaming publication. Older recordings keep
    /// their minimum-chunk origin; this value aligns retained playback and later retries.
    var transcriptPresentationOrigin: MeetingMediaTime? = nil
    var retention: MeetingRetentionState
    var processingAttempts: [MeetingProcessingAttempt]
    var updatedAt: Date
    /// Set when the user dismisses a recoverable session so it is not re-offered on next launch.
    /// Optional so pre-M2 persisted manifests still decode.
    var recoveryResolvedAt: Date? = nil
    /// The user's markdown notes. Nil when empty; optional so earlier manifests decode.
    var notes: String? = nil
    /// Optional so sessions saved before calendar support still decode.
    var calendarLink: MeetingCalendarLink? = nil
    /// The user said this recording is not the suggested calendar event.
    var calendarLinkDeclined: Bool? = nil
    /// The call seen when recording started, which decides the calendar event.
    var callLink: MeetingCallLink? = nil
    /// Set when the transcript named a meeting that still had its automatic name.
    /// Optional so sessions saved before generated titles still decode.
    var generatedTitle: MeetingGeneratedTitle? = nil
    /// Present only while this value holds no transcript, see `listed`. Never in a file.
    private(set) var transcriptDigest: MeetingTranscriptDigest? = nil

    /// Two recordings may have the exact same start. Break ties the same way in the guest list,
    /// the combined account history and the local snapshot, independent of directory enumeration.
    static func historyPrecedes(_ first: Self, _ second: Self) -> Bool {
        first.startedAt == second.startedAt ? first.id.uuidString < second.id.uuidString : first.startedAt > second.startedAt
    }

    /// The meeting for a list, without the segments of its transcript. One that has none loses nothing and stays whole.
    var listed: MeetingSession {
        guard !self.transcriptSegments.isEmpty else { return self }
        var listed = self
        listed.transcriptDigest = MeetingTranscriptDigest(self.transcriptSegments)
        listed.transcriptSegments = []
        return listed
    }

    /// The meeting with the words of its file, for whatever was made from them before `ReadableText` could read them.
    var asSaved: MeetingSession {
        guard self.transcriptSegments.contains(where: { $0.$text.saved != $0.text }) else { return self }
        var session = self
        for index in session.transcriptSegments.indices { session.transcriptSegments[index].text = self.transcriptSegments[index].$text.saved }
        return session
    }

    /// The transcript is on the disk and not in this value.
    var needsTranscript: Bool { self.transcriptDigest != nil }
    var segmentCount: Int { self.transcriptDigest?.segmentCount ?? self.transcriptSegments.count }
    /// Something other than echoes to copy, export or read.
    var hasTextToExport: Bool { self.transcriptDigest?.hasText ?? self.transcriptSegments.contains { !$0.isEcho } }

    /// What a default title adds after its base: the start date and time.
    static func defaultTitleStamp(_ startedAt: Date) -> String {
        " · \(startedAt.formatted(.dateTime.year().month(.abbreviated).day().hour().minute()))"
    }

    init(
        id: MeetingSessionID = UUID(),
        configuration: MeetingCaptureConfiguration,
        startedAt: Date = Date(),
        timebase: MeetingTimebaseMetadata
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.defaultTitleBase = configuration.timestampDefaultTitle == true ? configuration.title : nil
        self.title = self.defaultTitleBase.map { "\($0)\(Self.defaultTitleStamp(startedAt))" } ?? configuration.title
        self.languageCode = configuration.languageCode
        self.mode = configuration.mode
        self.audioStorageMode = configuration.audioStorageMode
        self.maskSavedVoices = configuration.audioStorageMode == .retainedFiles ? configuration.maskSavedVoices : nil
        self.requiresEncryptedPersistence = configuration.requiresEncryptedPersistence
        self.speakerLabelsEnabled = configuration.speakerLabelsEnabled
        self.speakerProcessingMode = configuration.speakerProcessingMode
        self.piiRedactionEnabled = configuration.piiRedactionEnabled
        self.platform = configuration.platform
        self.capturedApplication = configuration.effectiveApplicationAudioScope == .systemAudio ? nil : configuration.application
        self.applicationAudioScope = configuration.applicationAudioScope
        self.selectedMicrophone = configuration.microphone
        self.locationName = configuration.locationName
        self.externalID = configuration.externalID
        self.startedAt = startedAt
        self.timebase = timebase
        if timebase.recordingTimePolicy == .hostMonotonicV1
            || (configuration.mode.capturesComputerAudio && configuration.effectiveSpeakerProcessingMode == .streaming),
            timebase.machTimebaseDenominator > 0
        {
            let seconds = Double(timebase.startedHostTime) * Double(timebase.machTimebaseNumerator)
                / Double(timebase.machTimebaseDenominator) / 1_000_000_000
            let scale: Int32 = timebase.recordingTimePolicy == .hostMonotonicV1 ? 1_000_000_000 : 1_000_000
            if seconds.isFinite, seconds >= 0, seconds < Double(Int64.max) / Double(scale) {
                self.transcriptPresentationOrigin = .init(value: Int64((seconds * Double(scale)).rounded()), timescale: scale)
                self.transcriptTimeDomain = .meetingRelative
            }
        }
        self.state = .preparing
        self.events = []
        self.failures = []
        self.audioTracks = []
        self.speakers = []
        self.transcriptSegments = []
        self.transcriptCoverageGaps = nil
        // Informational; coordinator stamps it post-init from the current policy.
        self.retention = MeetingRetentionState(
            audioDeletedAt: nil,
            meetingDeletedAt: nil,
            retainAudioUntil: nil
        )
        self.processingAttempts = []
        self.updatedAt = startedAt
    }

    var effectiveApplicationAudioScope: MeetingApplicationAudioScope {
        self.mode == .systemAudio ? .systemAudio : (self.applicationAudioScope ?? .selectedApplication)
    }

    /// The name people see and edit. A default title keeps its start date and time only for exports
    /// and agents; every screen shows the date beside the name.
    var displayTitle: String { self.displayTitle(language: AppLocalization.language) }

    func displayTitle(language: PichiInterfaceLanguage, bundle: Bundle = .main) -> String {
        if let automaticTitle = self.automaticTitle {
            guard automaticTitle.algorithmVersion == MeetingAutomaticTitle.supportedAlgorithmVersion else { return self.title }
            guard let rawLanguage = automaticTitle.languageCode,
                  let titleLanguage = PichiInterfaceLanguage(rawValue: rawLanguage) else {
                // Earlier generated snapshots already retain their original output language.
                // Remove only the separator our prior automatic renderer appended. The
                // admitted store read backfills a real dominant language from this recording.
                if let separator = self.title.range(of: " · ") { return String(self.title[..<separator.lowerBound]) }
                return self.title
            }
            return AppLocalization.text(automaticTitle.localizationKey, language: titleLanguage, bundle: bundle)
        }
        guard let defaultBase = self.defaultTitleBase else {
            // Default titles saved before `defaultTitleBase` existed lose their stamp too.
            let stamp = Self.defaultTitleStamp(self.startedAt)
            guard self.title.hasSuffix(stamp), self.title.count > stamp.count else { return self.title }
            return String(self.title.dropLast(stamp.count))
        }
        // Pichi: the app's own names follow the interface language. An in-room recording can carry its name in any
        // language, so its kind names it; the plain "Meeting" stays plain in every kind.
        if defaultBase == "Meeting" { return AppLocalization.text(defaultBase, language: language, bundle: bundle) }
        guard self.mode == .inRoom else { return defaultBase }
        return AppLocalization.text("In-room meeting", language: language, bundle: bundle)
    }

    /// Only this recording's saved place name or localized address, never another record's place or a geocoder request.
    /// Private content stays concealed even when a caller builds metadata independently of its title.
    func savedLocationLabel(language: PichiInterfaceLanguage) -> String? {
        guard !self.isLocalContentConcealed else { return nil }
        return self.locationName ?? self.location?.address(for: language)
    }

    var effectiveSpeakerProcessingMode: MeetingSpeakerProcessingMode {
        self.speakerProcessingMode ?? .afterRecording
    }

    /// Unlocalized resource key, or the imported app name for narrow legacy sessions.
    var audioSourceDisplayName: String {
        if self.mode == .inRoom { return "In-room meeting" }
        if self.effectiveApplicationAudioScope == .systemAudio { return "System audio" }
        return self.capturedApplication?.displayName ?? "Meeting audio"
    }

    var duration: TimeInterval {
        if self.timebase.recordingTimePolicy == .hostMonotonicV1,
           let end = self.timebase.endedHostTime, end >= self.timebase.startedHostTime,
           self.timebase.machTimebaseDenominator > 0 {
            return Double(end - self.timebase.startedHostTime) * Double(self.timebase.machTimebaseNumerator)
                / Double(self.timebase.machTimebaseDenominator) / 1_000_000_000
        }
        return (self.endedAt ?? Date()).timeIntervalSince(self.startedAt)
    }

    /// Current coverage wins over historical diagnostic events after a successful retry.
    var hasIncompleteTranscriptCoverage: Bool {
        if let complete = self.transcriptIsComplete { return !complete }
        return self.transcriptCoverageGaps?.isEmpty == false
            || self.events.contains { $0.kind == .transcriptCoverageIncomplete }
    }

    var microphoneEchoWarning: String? {
        guard self.mode.capturesComputerAudio else { return nil }
        switch self.state {
        case .preparing, .recording, .recordingDegraded, .stopping:
            guard self.events.last(where: { $0.kind == .echoFilteringUnavailable || $0.kind == .echoFilteringRestored })?.kind == .echoFilteringUnavailable else { return nil }
        default:
            // A short raw tail at Stop is kept too, but is not a failed AEC attempt. The explicit
            // status event distinguishes an actual filtering fallback from that final partial frame.
            guard self.events.contains(where: { $0.kind == .echoFilteringUnavailable }) else { return nil }
        }
        return MeetingMicrophoneEchoProtection.unfiltered.transcriptWarning
    }

    /// Canonical identities remain available to corrections and undo, including hidden records.
    var activeSpeakers: [MeetingSessionSpeaker] {
        self.speakers.filter { $0.mergedIntoSpeakerID == nil }
    }

    /// Generated identities need readable speech before entering the visible roster. Keep
    /// records and numbers intact for evidence, aliases, manual corrections and undo.
    var readableSpeakers: [MeetingSessionSpeaker] {
        let aliases = Dictionary(self.speakers.compactMap { speaker in
            speaker.mergedIntoSpeakerID.map { (speaker.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let isAlwaysVisible: (MeetingSessionSpeaker) -> Bool = {
            $0.usesCustomDisplayName == true || ($0.generatedParticipantNumber == nil && $0.identityIsProvisional == nil)
        }
        // A finished meeting keeps every word as a segment, and each row of the list asks for its speakers:
        // stop at the word that settles the last one, and read a word only for a speaker still unsettled.
        var unheard = Set(self.speakers.filter { $0.mergedIntoSpeakerID == nil && !isAlwaysVisible($0) }.map(\.id))
        let resolved: (SessionSpeakerID) -> SessionSpeakerID = { heard in
            var id = heard, visited = Set<SessionSpeakerID>()
            while let target = aliases[id], visited.insert(id).inserted { id = target }
            return id
        }
        for id in self.transcriptDigest?.heardSpeakerIDs ?? [] { unheard.remove(resolved(id)) }
        for segment in self.transcriptSegments {
            if unheard.isEmpty { break }
            guard let speakerID = segment.speakerID, case let id = resolved(speakerID) else { continue }
            if unheard.contains(id), !segment.isEcho, segment.hasReadableContent { unheard.remove(id) }
        }
        return self.speakers.filter { $0.mergedIntoSpeakerID == nil && (isAlwaysVisible($0) || !unheard.contains($0.id)) }
    }

    mutating func renameSpeaker(id: SessionSpeakerID, to displayName: String) throws {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw MeetingDomainError.emptySpeakerName }
        guard let index = self.speakers.firstIndex(where: { $0.id == id }),
              self.speakers[index].mergedIntoSpeakerID == nil
        else {
            throw MeetingDomainError.speakerNotFound
        }
        guard self.speakers[index].displayName != trimmed else { return }
        self.speakers[index].displayName = trimmed
        self.speakers[index].usesCustomDisplayName = true
        self.updatedAt = Date()
    }

    /// A meeting-local user assertion, separate from the enrolled voice profile and native
    /// acoustic evidence. Corrections run only after capture and processing have joined.
    /// The manual action supplies one captured interface template for formatting generated
    /// labels. Background observations instead retain their producing attempt's template.
    mutating func setLocalUserSpeaker(id: SessionSpeakerID?, speakerNameFormat: String) throws {
        if let id {
            guard self.activeSpeakers.contains(where: { $0.id == id }) else {
                throw MeetingDomainError.speakerNotFound
            }
        }
        var changed = false
        for index in self.speakers.indices {
            let wasLocalUser = self.speakers[index].isLocalUser
            let isLocalUser = self.speakers[index].mergedIntoSpeakerID == nil && self.speakers[index].id == id
            // An explicit "This is me" replaces an alias with the owner label. A former
            // owner returns to its reserved participant number, including legacy aliases.
            // Other participants' aliases and all acoustic evidence remain untouched.
            if wasLocalUser || isLocalUser {
                if self.speakers[index].usesCustomDisplayName == true {
                    self.speakers[index].usesCustomDisplayName = false
                    changed = true
                }
                if self.speakers[index].generatedParticipantNumber == nil {
                    // Zero keeps a selected legacy owner unnumbered until demotion; the
                    // existing allocator then gives a former owner an unused positive slot.
                    self.speakers[index].generatedParticipantNumber = 0
                    changed = true
                }
            }
            if isLocalUser, self.speakers[index].identityIsProvisional == true {
                self.speakers[index].identityIsProvisional = false
                changed = true
            }
            if self.speakers[index].isLocalUser != isLocalUser {
                self.speakers[index].isLocalUser = isLocalUser
                changed = true
            }
        }
        guard changed else { return }
        self.speakers = MeetingSessionSpeaker.numberingGeneratedParticipants(self.speakers,
            speakerNameFormat: speakerNameFormat)
        self.updatedAt = Date()
    }

    /// The reading projection can group a raw speaker into another participant's continuing
    /// turn. Selecting the raw speaker again is then an explicit correction, not a no-op.
    /// The same confirmation also resolves legacy uncertainty without modern provenance.
    mutating func reassignSegment(
        id: MeetingTranscriptSegmentID,
        to speakerID: SessionSpeakerID,
        replacingReadingSpeakerID: SessionSpeakerID? = nil
    ) throws {
        guard let segmentIndex = self.transcriptSegments.firstIndex(where: { $0.id == id }) else {
            throw MeetingDomainError.segmentNotFound
        }
        guard let target = self.speakers.first(where: { $0.id == speakerID }),
              target.mergedIntoSpeakerID == nil
        else {
            throw MeetingDomainError.speakerNotFound
        }
        self.reassignValidatedSegment(at: segmentIndex, to: speakerID,
            isReadUnderAnother: replacingReadingSpeakerID.map { $0 != speakerID } == true)
    }

    /// Single and grouped corrections share the same assignment semantics. The caller
    /// validates the active target and member indices once before a group is mutated, so
    /// changing a long paragraph never repeats full transcript or participant scans.
    @discardableResult
    mutating func reassignValidatedSegment(
        at index: Int,
        to speakerID: SessionSpeakerID,
        isReadUnderAnother: Bool = false
    ) -> Bool {
        precondition(self.transcriptSegments.indices.contains(index))
        guard self.transcriptSegments[index].speakerID != speakerID
            || self.transcriptSegments[index].speakerAttribution != nil
            || self.transcriptSegments[index].speakerAttributionInference != nil
            || self.transcriptSegments[index].attributionState.map({ $0 != .assigned }) == true
            || self.transcriptSegments[index].overlap != .none
            || (self.transcriptSegments[index].speakerIdentityIsProvisional == true
                && self.transcriptSegments[index].isUserSpeakerAssigned != true)
            || isReadUnderAnother else { return false }
        self.transcriptSegments[index].speakerID = speakerID
        self.transcriptSegments[index].isUserSpeakerAssigned = true
        self.transcriptSegments[index].speakerAttribution = nil
        self.transcriptSegments[index].speakerAttributionInference = nil
        self.transcriptSegments[index].attributionState = .assigned
        self.transcriptSegments[index].overlap = .none
        self.transcriptSegments[index].revision += 1
        self.updatedAt = Date()
        return true
    }

    /// Gives one unresolved segment its own manual speaker identity. The identity is intentionally
    /// scoped to this segment: naming one unknown must never rename or relabel another unknown.
    @discardableResult
    mutating func nameUnknownSegment(
        id: MeetingTranscriptSegmentID,
        displayName: String,
        speakerID: SessionSpeakerID = UUID()
    ) throws -> SessionSpeakerID {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw MeetingDomainError.emptySpeakerName }
        guard let segmentIndex = self.transcriptSegments.firstIndex(where: { $0.id == id }) else {
            throw MeetingDomainError.segmentNotFound
        }
        guard self.transcriptSegments[segmentIndex].speakerID == nil else {
            throw MeetingDomainError.segmentAlreadyAssigned
        }
        guard let trackKind = self.audioTracks.first(where: {
            $0.id == self.transcriptSegments[segmentIndex].sourceTrackID
        })?.kind else {
            throw MeetingDomainError.segmentTrackNotFound
        }

        self.speakers.append(MeetingSessionSpeaker(
            id: speakerID,
            displayName: trimmed,
            diarizationClusterID: nil,
            trackKind: trackKind,
            isLocalUser: false,
            identityCandidates: [],
            usesCustomDisplayName: true
        ))
        self.transcriptSegments[segmentIndex].speakerID = speakerID
        self.transcriptSegments[segmentIndex].isUserSpeakerAssigned = true
        self.transcriptSegments[segmentIndex].overlap = .none
        self.transcriptSegments[segmentIndex].speakerAttribution = nil
        self.transcriptSegments[segmentIndex].speakerAttributionInference = nil
        self.transcriptSegments[segmentIndex].attributionState = .assigned
        self.transcriptSegments[segmentIndex].revision += 1
        self.updatedAt = Date()
        return speakerID
    }

    mutating func mergeSpeakers(_ sourceID: SessionSpeakerID, into targetID: SessionSpeakerID) throws {
        guard sourceID != targetID else { throw MeetingDomainError.cannotMergeSpeakerWithItself }
        guard let sourceIndex = self.speakers.firstIndex(where: { $0.id == sourceID }),
              self.speakers[sourceIndex].mergedIntoSpeakerID == nil,
              let targetIndex = self.speakers.firstIndex(where: { $0.id == targetID }),
              self.speakers[targetIndex].mergedIntoSpeakerID == nil
        else {
            throw MeetingDomainError.speakerNotFound
        }
        let source = self.speakers[sourceIndex]
        let target = self.speakers[targetIndex]
        guard !source.isLocalUser, !target.isLocalUser, source.trackKind == target.trackKind else {
            throw MeetingDomainError.cannotMergeSpeakers
        }
        for index in self.transcriptSegments.indices where self.transcriptSegments[index].speakerID == sourceID {
            self.transcriptSegments[index].speakerID = targetID
            self.transcriptSegments[index].isUserSpeakerAssigned = true
            self.transcriptSegments[index].speakerAttribution = nil
            self.transcriptSegments[index].speakerAttributionInference = nil
            self.transcriptSegments[index].revision += 1
        }
        self.speakers[sourceIndex].mergedIntoSpeakerID = targetID
        self.updatedAt = Date()
    }

    func validateForPersistence() throws {
        guard !self.needsTranscript else { throw MeetingDomainError.transcriptNotLoaded }
        guard self.schemaVersion > 0,
              self.schemaVersion <= Self.currentSchemaVersion
        else {
            throw MeetingModelValidationError.unsupportedSchema(self.schemaVersion)
        }
        guard MeetingLanguageCode.isValid(self.languageCode) else {
            throw MeetingModelValidationError.unsupportedLanguage
        }
        if self.isScreenRecording == true {
            guard self.state == .completed, let end = self.endedAt, end > self.startedAt,
                  self.timebase.machTimebaseDenominator > 0, self.profileOwnership != nil,
                  self.mode == .inRoom, self.capturedApplication == nil, self.applicationAudioScope == nil,
                  self.selectedMicrophone.captureDeviceID.isEmpty, self.audioStorageMode == .retainedFiles,
                  self.requiresEncryptedPersistence != true, self.maskSavedVoices != true, self.piiRedactionEnabled != true,
                  self.audioTracks.isEmpty, self.transcriptSegments.isEmpty, self.speakers.isEmpty,
                  self.processingAttempts.isEmpty, self.resultSidecarReference == nil, self.transcriptIsComplete == nil
            else { throw MeetingModelValidationError.invalidTrackSet }
            return
        }
        guard !self.selectedMicrophone.captureDeviceID.isEmpty else {
            throw MeetingModelValidationError.missingMicrophone
        }
        if let endedAt = self.endedAt, endedAt < self.startedAt {
            throw MeetingModelValidationError.invalidTimeRange
        }
        guard self.timebase.machTimebaseDenominator > 0 else {
            throw MeetingModelValidationError.invalidTimebase
        }
        try MeetingCaptureConfiguration.validateAudioSource(
            mode: self.mode, scope: self.effectiveApplicationAudioScope, application: self.capturedApplication
        )

        let trackIDs = Set(self.audioTracks.map(\.id))
        guard trackIDs.count == self.audioTracks.count else {
            throw MeetingModelValidationError.duplicateTrackID
        }
        let trackKinds = self.audioTracks.map(\.kind)
        guard Set(trackKinds).count == trackKinds.count else {
            throw MeetingModelValidationError.duplicateTrackKind
        }
        if [.recording, .recordingDegraded, .stopping, .processing, .completed, .interrupted]
            .contains(self.state)
        {
            let expectedKinds: Set<MeetingAudioTrackKind> = self.mode.capturesComputerAudio
                ? [.applicationAudio, .microphone]
                : [.microphone]
            guard Set(trackKinds) == expectedKinds else {
                throw MeetingModelValidationError.invalidTrackSet
            }
        }

        var chunkIDs = Set<MeetingAudioChunkID>()
        for track in self.audioTracks {
            // Numbers name files, so they only have to rise. A gap is a file that is not there,
            // and it must not make the rest of the recording impossible to save or open.
            let sequences = track.chunks.map(\.sequence)
            guard sequences.allSatisfy({ $0 >= 0 }),
                  zip(sequences, sequences.dropFirst()).allSatisfy({ $0.0 < $0.1 })
            else {
                throw MeetingModelValidationError.invalidChunkSequence
            }
            if let format = track.format,
               format.sampleRate <= 0 || format.channelCount <= 0
            {
                throw MeetingModelValidationError.invalidAudioFormat
            }
            if let firstPresentationTime = track.timebase.firstPresentationTime {
                try Self.validateMediaTime(firstPresentationTime)
            }
            if let lastPresentationTime = track.health.lastPresentationTime {
                try Self.validateMediaTime(lastPresentationTime)
            }
            for chunk in track.chunks {
                guard chunkIDs.insert(chunk.id).inserted else {
                    throw MeetingModelValidationError.duplicateChunkID
                }
                try Self.validateMediaTime(chunk.presentationStart)
                try Self.validateMediaTime(chunk.presentationEnd)
                guard chunk.presentationEnd >= chunk.presentationStart else {
                    throw MeetingModelValidationError.invalidTimeRange
                }
                let pathComponents = URL(fileURLWithPath: chunk.relativeFilePath).pathComponents
                guard !chunk.relativeFilePath.hasPrefix("/"), !pathComponents.contains("..") else {
                    throw MeetingModelValidationError.invalidRelativePath
                }
                for discontinuity in chunk.discontinuities {
                    if let presentationTime = discontinuity.presentationTime {
                        try Self.validateMediaTime(presentationTime)
                    }
                }
                if chunk.finalizationState == .finalized {
                    guard !chunk.sha256.isEmpty, chunk.byteCount > 0 else {
                        throw MeetingModelValidationError.incompleteFinalizedChunk
                    }
                }
            }
        }
        if let firstPresentationTime = self.timebase.firstPresentationTime {
            try Self.validateMediaTime(firstPresentationTime)
        }

        if let origin = self.transcriptPresentationOrigin {
            try Self.validateMediaTime(origin)
            guard self.transcriptTimeDomain == .meetingRelative, origin.seconds >= 0 else { throw MeetingModelValidationError.invalidTimebase }
        }
        try self.validateTranscriptStructure()
        // Historical attempts keep their original request language. Backend capabilities are
        // checked when processing starts; persistence must also read older installed providers.
        for attempt in self.processingAttempts {
            for code in [attempt.languageCode, attempt.retainedTranscriptLanguageCode].compactMap({ $0 }) {
                guard MeetingLanguageCode.isValid(code) else {
                    throw MeetingModelValidationError.unsupportedLanguage
                }
            }
        }
        let completedLanguage = self.processingAttempts.last(where: {
            $0.stage == .completed && $0.completedAt != nil && $0.errorCode == nil && $0.languageCode != nil
        })?.languageCode
        let retainedLanguage = self.processingAttempts.reversed().compactMap(\.retainedTranscriptLanguageCode).first
        if let transcriptLanguage = completedLanguage ?? retainedLanguage, transcriptLanguage != self.languageCode {
            // Older snapshots labeled retained text with the pending request. Let recovery
            // repair that state once instead of making the stored transcript unreadable.
            let latest = self.processingAttempts.last(where: { $0.languageCode != nil })
            let legacyPending = [.processing, .interrupted].contains(self.state)
                && latest?.completedAt == nil && latest?.errorCode == nil
                && latest?.languageCode == self.languageCode && latest?.retainedTranscriptLanguageCode == nil
            guard legacyPending else { throw MeetingModelValidationError.unsupportedLanguage }
        }
    }

    private static func validateMediaTime(_ time: MeetingMediaTime) throws {
        guard time.timescale > 0 else {
            throw MeetingModelValidationError.invalidMediaTimescale
        }
    }
}

extension MeetingSession {
    /// Leading whitespace is kept so an indented first list item survives.
    nonisolated static func normalizedNotes(_ text: String) -> String? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var trimmed = Substring(text)
        while let last = trimmed.last, last.isWhitespace {
            trimmed.removeLast()
        }
        return String(trimmed)
    }

    nonisolated var savesAudio: Bool {
        self.audioStorageMode != .memoryOnly
    }

    nonisolated var hasFinalizedAudio: Bool {
        self.audioTracks.contains { track in
            track.chunks.contains { $0.finalizationState == .finalized && $0.byteCount > 0 }
        }
    }

    /// The prior transcript may still be valid when a new transcription was interrupted.
    nonisolated var retainedCompletedLanguage: String? {
        guard !self.transcriptSegments.isEmpty else { return nil }
        if self.state == .completed { return self.languageCode }
        if let completed = self.processingAttempts.last(where: {
            $0.stage == .completed && $0.completedAt != nil && $0.errorCode == nil && $0.languageCode != nil
        })?.languageCode { return completed }
        return self.processingAttempts.reversed().compactMap(\.retainedTranscriptLanguageCode).first
    }

    nonisolated func restoringCompletedResult() -> Self? {
        guard [.processing, .interrupted].contains(self.state),
              let language = self.retainedCompletedLanguage else { return nil }
        var session = self
        session.languageCode = language
        session.state = .completed
        let now = Date()
        for index in session.processingAttempts.indices where session.processingAttempts[index].completedAt == nil {
            session.processingAttempts[index].completedAt = now
            session.processingAttempts[index].errorCode = session.processingAttempts[index].errorCode ?? "interrupted"
        }
        session.updatedAt = now
        return session
    }

    /// Shared retry/recovery predicate: ended, with at least one finalized non-empty chunk.
    nonisolated var hasRetryableAudio: Bool {
        self.retention.audioDeletedAt == nil && self.endedAt != nil && self.hasFinalizedAudio
    }

    /// The list and the meeting page both offer the saved audio first, before a new recording.
    nonisolated var offersTranscriptionRetry: Bool {
        self.hasRetryableAudio && (self.state == .failed || self.state == .interrupted)
    }

    /// Capture ended without Stop and nothing has been transcribed since, so the recording,
    /// not the transcription, is what was interrupted.
    nonisolated var stoppedRecordingByItself: Bool {
        self.state == .interrupted
            && self.events.contains { $0.kind == .captureStoppedUnexpectedly }
            && !self.processingAttempts.contains { $0.stage != .pending }
    }
}

nonisolated enum MeetingDomainError: LocalizedError, Equatable {
    case emptySpeakerName
    case speakerNotFound
    case segmentNotFound
    case segmentAlreadyAssigned
    case segmentTrackNotFound
    case cannotMergeSpeakerWithItself
    case cannotMergeSpeakers
    case emptyMeetingTitle
    case emptyTranscriptText
    case staleTranscriptEdit
    case transcriptNotLoaded

    var errorDescription: String? {
        switch self {
        case .emptySpeakerName:
            return AppLocalization.text("Speaker name cannot be empty.")
        case .speakerNotFound:
            return AppLocalization.text("The speaker is no longer part of this meeting.")
        case .segmentNotFound:
            return AppLocalization.text("This transcript line is no longer part of the meeting.")
        case .segmentAlreadyAssigned:
            return AppLocalization.text("This transcript line already has a speaker.")
        case .segmentTrackNotFound:
            return AppLocalization.text("The transcript line's audio track is no longer available.")
        case .cannotMergeSpeakerWithItself:
            return AppLocalization.text("A speaker can't be merged into itself.")
        case .cannotMergeSpeakers:
            return AppLocalization.text("These speakers can't be merged.")
        case .emptyTranscriptText:
            return AppLocalization.text("Transcript text cannot be empty.")
        case .staleTranscriptEdit:
            return AppLocalization.text("This paragraph changed while you were editing. Reopen it and try again.")
        case .emptyMeetingTitle:
            return AppLocalization.text("Meeting title cannot be empty.")
        case .transcriptNotLoaded:
            return AppLocalization.text("The completed transcript could not be loaded.")
        }
    }
}

nonisolated enum MeetingModelValidationError: LocalizedError, Equatable {
    case unsupportedSchema(Int)
    case unsupportedLanguage
    case missingMicrophone
    case missingOnlineApplication
    case unexpectedInRoomApplication
    case unexpectedSystemAudioApplication
    case duplicateTrackID
    case duplicateTrackKind
    case invalidTrackSet
    case invalidChunkSequence
    case duplicateChunkID
    case invalidTimeRange
    case invalidMediaTimescale
    case invalidTimebase
    case invalidAudioFormat
    case invalidRelativePath
    case incompleteFinalizedChunk
    case duplicateSpeakerID
    case duplicateSegmentID
    case missingSegmentTrack
    case missingSegmentSpeaker
    case invalidSpeakerAttribution

    var errorDescription: String? {
        switch self {
        case .invalidSpeakerAttribution:
            return AppLocalization.text("The transcript contains inconsistent speaker attribution metadata.")
        case let .unsupportedSchema(version):
            return AppLocalization.format("Unsupported meeting schema version %@.", String(describing: version))
        case .unsupportedLanguage:
            return AppLocalization.text("Choose a supported meeting language from Recording settings.")
        case .missingMicrophone:
            return AppLocalization.text("A microphone must be selected.")
        case .missingOnlineApplication:
            return AppLocalization.text("An online meeting application must be selected.")
        case .unexpectedSystemAudioApplication:
            return AppLocalization.text("System audio cannot be restricted to an application.")
        case .unexpectedInRoomApplication:
            return AppLocalization.text("In-room meetings cannot include an application-audio source.")
        case .duplicateTrackID, .duplicateTrackKind, .invalidTrackSet:
            return AppLocalization.text("The meeting has an invalid audio track manifest.")
        case .invalidChunkSequence, .duplicateChunkID, .invalidTimeRange, .invalidMediaTimescale,
             .invalidTimebase, .invalidAudioFormat, .invalidRelativePath, .incompleteFinalizedChunk:
            return AppLocalization.text("The meeting has an invalid audio chunk manifest.")
        case .duplicateSpeakerID, .duplicateSegmentID, .missingSegmentTrack, .missingSegmentSpeaker:
            return AppLocalization.text("The meeting transcript contains invalid references.")
        }
    }
}

/// Resumed by the coordinator once its MainActor work lands, before the upgrade opens the gate.
final nonisolated class MeetingCaptureMethodChangeAck: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var resumedEarly = false

    /// Bounded: a dropped event (generation guard) never resumes, and an unbounded wait would deadlock the transition.
    func wait(timeoutSeconds: Double = 2.0) async {
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            self?.resume()
        }
        await withCheckedContinuation { continuation in
            let shouldResumeNow = self.lock.withLock { () -> Bool in
                if self.resumedEarly { return true }
                self.continuation = continuation
                return false
            }
            if shouldResumeNow { continuation.resume() }
        }
        timeoutTask.cancel()
    }

    func resume() {
        let pending = self.lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { self.resumedEarly = true }
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        pending?.resume()
    }
}

/// The scope ScreenCaptureKit was filtering to for this capture. `nil` when the runtime has no
/// ScreenCaptureKit stream at all (in-room microphone-only capture).
nonisolated enum MeetingCaptureScope {
    case systemAudio
    case display
    case window
}

nonisolated struct MeetingCaptureStartResult {
    var tracks: [MeetingAudioTrack]
    var firstPresentationTime: MeetingMediaTime?
    var captureScope: MeetingCaptureScope? = nil
}

nonisolated struct MeetingCaptureStopResult {
    var tracks: [MeetingAudioTrack]
    var stoppedAt: Date
    var stoppedHostTime: UInt64? = nil
    var transcriptionDeferred: Bool = false
    var liveCoverageIncomplete: Bool = false
    /// Live recognition shed an interval of this recording and kept running.
    var liveAudioShed: Bool = false
    /// Ephemeral, one-shot evidence for this stop only. Never encoded with a session or a retry.
    var nameCallSpeakers: (@Sendable (inout MeetingSession) -> Void)? = nil
}

nonisolated struct MeetingProcessingResult: Codable {
    var postProcessing: MeetingPostProcessingArtifact? = nil
    var speakers: [MeetingSessionSpeaker]
    var segments: [MeetingTranscriptSegment]
    var attempt: MeetingProcessingAttempt
    var skippedChunkIDs: [MeetingAudioChunkID] = []
    var coverageGaps: [MeetingTranscriptCoverageGap] = []
    /// Present only on the canonical path: the sidecar was written and read-back verified before
    /// this result was returned, so the coordinator may persist the reference with the session.
    var resultSidecarReference: MeetingResultSidecarReference? = nil
    var isComplete: Bool = true
}

/// Resume point written after the application-audio pass so a retry can skip re-diarizing and
/// re-transcribing that track. `trackFingerprints` cover every track's finalized, byteCount>0
/// chunks (origin depends on all chunks), but deliberately NOT `embeddingIndexByTrack`: only the
/// microphone pass reads `embeddingIndexByTrack[.microphone]`, so a resumed run keeps the
/// embeddings already stored on `MeetingSessionSpeaker` instead of rebuilding that index.
/// No pipelineVersion bump for batch de-drift: this checkpoint snapshots only the application-audio
/// pass; the mic pass re-derives its correction deterministically from `clockDrift` every run.
nonisolated struct MeetingProcessingCheckpoint: Codable, Equatable {
    static let currentVersion = 2

    /// Immutable identity of the diarization implementation used to produce persisted speaker
    /// state. A dependency or configuration change must update this value so stale checkpoints
    /// cannot be resumed with different clustering behavior.
    /// Legacy compatibility uses the offline diarizer. Registered backends freeze
    /// their own artifact identity in MeetingFinalProcessingConfiguration.
    static let currentDiarizationFingerprint =
        "FluidAudio-offline-v1@3fd63887eef1dc25edea8263ce4b44aa854d898b;config=community-default-v1"

    nonisolated struct ChunkFingerprint: Codable, Equatable {
        var id: MeetingAudioChunkID
        var byteCount: Int64
        var sha256: String
        var clockMappingDigest: String? = nil
    }

    nonisolated struct SpeechInterval: Codable, Equatable {
        var start: TimeInterval
        var end: TimeInterval
    }

    var version: Int
    var sessionID: MeetingSessionID
    var pipelineVersion: Int
    var asrProvider: String
    var asrModel: String
    var languageCode: String
    var diarizationFingerprint: String
    var completedTrackID: MeetingAudioTrackID
    var trackFingerprints: [MeetingAudioTrackID: [ChunkFingerprint]]
    var speakers: [MeetingSessionSpeaker]
    var segments: [MeetingTranscriptSegment]
    var remoteSpeech: [SpeechInterval]
    var speakerIDByKey: [String: SessionSpeakerID]
    var nextRemoteSpeaker: Int
    var nextMicrophoneSpeaker: Int

    static func fingerprints(for tracks: [MeetingAudioTrack]) -> [MeetingAudioTrackID: [ChunkFingerprint]] {
        Dictionary(uniqueKeysWithValues: tracks.map { track in
            (
                track.id,
                track.chunks
                    .filter { $0.finalizationState == .finalized && $0.byteCount > 0 }
                    .map { ChunkFingerprint(id: $0.id, byteCount: $0.byteCount, sha256: $0.sha256,
                        clockMappingDigest: $0.clockMapping?.identityFingerprint) }
            )
        })
    }

    func isValid(
        session: MeetingSession,
        pipelineVersion: Int,
        provider: String,
        model: String,
        language: String,
        diarizationFingerprint: String = Self.currentDiarizationFingerprint,
        completedTrackID: MeetingAudioTrackID,
        expectedFingerprints: [MeetingAudioTrackID: [ChunkFingerprint]]
    ) -> Bool {
        self.version == Self.currentVersion
            && self.sessionID == session.id
            && self.pipelineVersion == pipelineVersion
            && self.asrProvider == provider
            && self.asrModel == model
            && self.languageCode == language
            && self.diarizationFingerprint == diarizationFingerprint
            && self.completedTrackID == completedTrackID
            && self.trackFingerprints == expectedFingerprints
    }
}

/// Pichi: what a correction changes in a meeting. The coordinator stores the result, and the page shows the same
/// result while it is being stored. Changed segments are answered as they were, for the undo.
nonisolated extension MeetingSession {
    /// A phrase read in one paragraph is stored word by word, so one correction can change several segments.
    /// All of them are checked before any changes.
    /// `speakerID` is the participant the paragraph was shown under. A word that only followed its neighbors
    /// to that participant would stop following them once edited, so it takes the participant over.
    mutating func apply(_ edits: [MeetingTranscriptTextEdit], shownUnder speakerID: SessionSpeakerID?) throws -> [MeetingTranscriptSegment] {
        let editsByID = Dictionary(edits.map { ($0.segmentID, $0) }, uniquingKeysWith: { first, _ in first })
        let indices = try self.indices(ofSegments: Set(editsByID.keys))
        guard indices.allSatisfy({ index in
            let segment = self.transcriptSegments[index]
            return editsByID[segment.id]?.expectedRevision == segment.revision
        }) else { throw MeetingDomainError.staleTranscriptEdit }
        let shownSpeakerID = self.activeSpeakers.first { $0.id == speakerID }?.id
        var previous: [MeetingTranscriptSegment] = []
        for index in indices {
            var segment = self.transcriptSegments[index]
            guard let text = editsByID[segment.id]?.text, text != segment.text else { continue }
            previous.append(segment)
            if let shownSpeakerID, segment.speakerID != shownSpeakerID || segment.speakerAttribution?.rule == .readingParticipantContext {
                segment.speakerID = shownSpeakerID
                segment.speakerAttribution = nil
                segment.attributionState = .assigned
            }
            segment.originalText = segment.originalText ?? segment.heardText ?? segment.$text.saved
            segment.heardText = nil
            segment.isUserTextEdited = true
            segment.text = text
            segment.revision += 1
            self.transcriptSegments[index] = segment
            self.updatedAt = Date()
        }
        return previous
    }

    /// Gives a paragraph to another participant. A word stored under them already changes only when it is read under
    /// somebody else: choosing its stored speaker is then a correction too.
    mutating func reassignSegments(
        ids: [MeetingTranscriptSegmentID], to speakerID: SessionSpeakerID,
        isReadUnderAnother: (MeetingTranscriptSegmentID) -> Bool
    ) throws -> [MeetingTranscriptSegment] {
        guard self.activeSpeakers.contains(where: { $0.id == speakerID }) else { throw MeetingDomainError.speakerNotFound }
        return try self.indices(ofSegments: Set(ids)).compactMap { index in
            let segment = self.transcriptSegments[index]
            return self.reassignValidatedSegment(
                at: index, to: speakerID,
                isReadUnderAnother: segment.isUserSpeakerAssigned != true && isReadUnderAnother(segment.id)
            ) ? segment : nil
        }
    }

    /// Names the unknown speaker of a whole paragraph. All its words get the one new participant.
    mutating func nameUnknownSegments(
        ids: [MeetingTranscriptSegmentID], displayName: String, speakerID: SessionSpeakerID
    ) throws -> [MeetingTranscriptSegment] {
        let indices = try self.indices(ofSegments: Set(ids))
        let previous = indices.map { self.transcriptSegments[$0] }
        guard !previous.isEmpty else { throw MeetingDomainError.segmentNotFound }
        guard let unknown = previous.first(where: { $0.speakerID == nil }) else { throw MeetingDomainError.segmentAlreadyAssigned }
        try self.nameUnknownSegment(id: unknown.id, displayName: displayName, speakerID: speakerID)
        for index in indices { self.reassignValidatedSegment(at: index, to: speakerID) }
        return previous
    }

    /// Names and merges of the speaker editor. A name typed for a speaker that is merged into another is left out.
    mutating func apply(_ edits: MeetingSpeakerEdits) throws {
        let merges = try edits.resolvedMerges()
        for source in merges.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            if let target = merges[source] { try self.mergeSpeakers(source, into: target) }
        }
        for (speakerID, name) in edits.names {
            guard self.speakers.contains(where: { $0.id == speakerID && $0.mergedIntoSpeakerID == nil }) else { continue }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            try self.renameSpeaker(id: speakerID, to: trimmed)
        }
    }

    private func indices(ofSegments ids: Set<MeetingTranscriptSegmentID>) throws -> [Int] {
        let indices = self.transcriptSegments.indices.filter { ids.contains(self.transcriptSegments[$0].id) }
        guard indices.count == ids.count else { throw MeetingDomainError.segmentNotFound }
        return indices
    }
}

nonisolated extension MeetingSession {
    /// Pure source admission shared by persistence and the grounded read-only helper.
    /// It does not resolve speech languages, models, credentials or audio resources.
    func validateTranscriptStructure() throws {
        guard self.schemaVersion > 0, self.schemaVersion <= Self.currentSchemaVersion else {
            throw MeetingModelValidationError.unsupportedSchema(self.schemaVersion)
        }
        guard self.startedAt.timeIntervalSinceReferenceDate.isFinite,
              self.endedAt?.timeIntervalSinceReferenceDate.isFinite != false else { throw MeetingModelValidationError.invalidTimeRange }
        if let endedAt, endedAt < self.startedAt { throw MeetingModelValidationError.invalidTimeRange }
        let trackIDs = Set(self.audioTracks.map(\.id))
        guard trackIDs.count == self.audioTracks.count else { throw MeetingModelValidationError.duplicateTrackID }
        let speakerIDs = Set(self.speakers.map(\.id))
        guard speakerIDs.count == self.speakers.count else {
            throw MeetingModelValidationError.duplicateSpeakerID
        }
        let segmentIDs = Set(self.transcriptSegments.map(\.id))
        guard segmentIDs.count == self.transcriptSegments.count else {
            throw MeetingModelValidationError.duplicateSegmentID
        }
        for segment in self.transcriptSegments {
            try Self.validateTranscriptMediaTime(segment.start)
            try Self.validateTranscriptMediaTime(segment.end)
            guard segment.end >= segment.start else {
                throw MeetingModelValidationError.invalidTimeRange
            }
            guard trackIDs.contains(segment.sourceTrackID) else {
                throw MeetingModelValidationError.missingSegmentTrack
            }
            if let speakerID = segment.speakerID, !speakerIDs.contains(speakerID) {
                throw MeetingModelValidationError.missingSegmentSpeaker
            }
            if let timing = segment.nativeTiming {
                guard timing.start.isFinite, timing.end.isFinite, timing.start >= 0, timing.end > timing.start,
                      abs(timing.start - segment.start.seconds) <= 0.001,
                      abs(timing.end - segment.end.seconds) <= 0.001 else {
                    throw MeetingModelValidationError.invalidTimeRange
                }
            }
            if let native = segment.nativeSpeakerAssignment {
                let tokens = native.tokens
                let epoch = tokens.first?.analysisEpochID
                let validCardinality: Bool
                if case .ambiguous = native { validCardinality = tokens.count >= 2 } else { validCardinality = true }
                guard validCardinality, Set(tokens).count == tokens.count,
                      tokens.allSatisfy({ $0.analysisEpochID == epoch
                          && $0.analysisEpochID.trackID == segment.sourceTrackID
                          && $0.analysisEpochID.ordinal >= 0 && $0.analysisEpochID.generation >= 0
                          && !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                    throw MeetingModelValidationError.invalidSpeakerAttribution
                }
            }
            if let attribution = segment.speakerAttribution {
                let references = attribution.candidates + attribution.background
                let tokens = attribution.rawAssignment.tokens + references.map(\.token)
                    + (attribution.selectedToken.map { [$0] } ?? [])
                let epoch = tokens.first?.analysisEpochID
                guard !attribution.unitID.isEmpty, attribution.policyVersion > 0,
                      (segment.nativeUnitID.map { $0 == attribution.unitID } ?? true),
                      (segment.nativeSpeakerAssignment.map { $0 == attribution.rawAssignment } ?? true),
                      !attribution.policyFingerprint.isEmpty,
                      attribution.selectedSpeakerID == segment.speakerID
                      || (
                          segment.speakerIdentityIsProvisional == true
                              && segment.isUserSpeakerAssigned != true
                              && segment.speakerID.map { id in self.speakers.contains {
                                  $0.id == id && $0.identityIsProvisional != nil
                              } } == true
                      ),
                      attribution.selectedSpeakerID == nil || attribution.selectedToken != nil
                        || attribution.rule == .readingParticipantContext,
                      attribution.selectedSpeakerID.map({ speakerIDs.contains($0) }) ?? true,
                      Set(attribution.candidates.map(\.token)).count == attribution.candidates.count,
                      tokens.allSatisfy({ $0.analysisEpochID == epoch
                          && $0.analysisEpochID.trackID == segment.sourceTrackID
                          && !$0.label.isEmpty && $0.analysisEpochID.ordinal >= 0 && $0.analysisEpochID.generation >= 0 }),
                      references.allSatisfy({ $0.speakerID.map { speakerIDs.contains($0) } ?? true })
                else { throw MeetingModelValidationError.invalidSpeakerAttribution }
            }
        }
    }

    private static func validateTranscriptMediaTime(_ time: MeetingMediaTime) throws {
        guard time.timescale > 0 else { throw MeetingModelValidationError.invalidMediaTimescale }
        guard time.seconds.isFinite, abs(time.seconds) < Double(Int.max) / 2 else { throw MeetingModelValidationError.invalidTimeRange }
    }
}
