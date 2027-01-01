import Foundation

// Timeline tracing is disabled in this model-free runner. Keep its private profile
// dependency synthetic so the harness cannot follow the user's active app identity.
nonisolated struct PrivateProfileSnapshot: Sendable {
    let id = "synthetic-runtime-probe"
    let generation: UUID
    let isReadable = false
    let isGuest = true
    func directory(_ component: String) -> URL { URL(fileURLWithPath: "/synthetic-runtime-probe").appendingPathComponent(component) }
}
nonisolated enum PrivateProfileStorage {
    static let current = PrivateProfileSnapshot(generation: UUID())
}


// A model-free typecheck of the actual prepared adapter plus the actual progressive ASR loop.
// ASR and speaker model witnesses record ownership and return synthetic timed words. Canonical
// assembly itself is covered by its existing actual-source word-attribution contract suite.
nonisolated struct ASRSegmentTiming: Codable, Sendable {}
nonisolated struct ASRTranscriptionResult: Sendable { let text: String; var confidence: Double = 0; var segmentTimings: [ASRSegmentTiming] = [] }
nonisolated struct MeetingAnalysisEpochID: Hashable, Sendable { let trackID: UUID; let ordinal: Int }
nonisolated struct MeetingBackendSpeakerToken: Hashable, Sendable { let analysisEpochID: MeetingAnalysisEpochID; let label: String }
nonisolated struct MeetingBackendSpeakerActivity: Sendable { let token: MeetingBackendSpeakerToken; let start: Double; let end: Double }
nonisolated struct MeetingSpeakerVoiceSamples: Sendable { static let maximumProfiles = 128; let token: MeetingBackendSpeakerToken; let clips: [[Float]] }
// Synthetic unit vectors are the only identity data in this harness. Native model output
// remains a witness; the production verifier and cosine/matcher rules are extracted unchanged.
nonisolated func syntheticVoiceVector(referenceDistance: Float = 0) -> [Float] {
    let cosine = 1 - referenceDistance
    return [cosine, sqrt(max(0, 1 - cosine * cosine))] + [Float](repeating: 0, count: 254)
}
nonisolated struct MeetingSpeakerVoiceProfile: Sendable {
    var token = MeetingBackendSpeakerToken(analysisEpochID: .init(trackID: UUID(), ordinal: 0), label: "slot-0")
    var embeddings = [syntheticVoiceVector(), syntheticVoiceVector()]
}
nonisolated struct MeetingSpeakerIdentityLink: Sendable {
    let token: MeetingBackendSpeakerToken
    let canonicalToken: MeetingBackendSpeakerToken
}
nonisolated struct MeetingOwnerVoiceProfileSnapshot: Sendable {
    var embeddings = [syntheticVoiceVector(), syntheticVoiceVector()]
}
nonisolated enum MeetingOwnerVoiceProfileStore {
    static func isValid(_ owner: MeetingOwnerVoiceProfileSnapshot) -> Bool {
        let profile = MeetingSpeakerVoiceProfile(embeddings: owner.embeddings)
        return MeetingSpeakerVoiceMatcher.distance(profile, profile).map { $0 <= 0.25 } ?? false
    }
}
nonisolated struct MeetingMaterializedSpanSamples: Sendable {}
nonisolated struct MeetingNemotronModelArtifact: Equatable, Sendable {
    struct Profile: Equatable, Sendable {
        enum Preference: Equatable { case cpuOnly, devicePreferred }
        var streamingImplementationFingerprint = "synthetic-pinned-profile"
        func acceptsStreamingImplementationFingerprint(_ value: String) -> Bool {
            value == "synthetic-legacy-anonymous" || verifiesStreamingOwner(implementationFingerprint: value)
        }
        func verifiesStreamingOwner(implementationFingerprint value: String) -> Bool {
            value == "synthetic-owner-v1" || usesAdaptiveStreamingOwnerEvidence(implementationFingerprint: value)
        }
        func usesAdaptiveStreamingOwnerEvidence(implementationFingerprint value: String) -> Bool {
            value == self.streamingImplementationFingerprint || verifiesLiveStreamingOwner(implementationFingerprint: value)
        }
        func verifiesLiveStreamingOwner(implementationFingerprint value: String) -> Bool {
            value == "synthetic-live" || value == "synthetic-live-cadence" || requiresFullStreamingOwnerEvidence(implementationFingerprint: value)
        }
        func requiresFullStreamingOwnerEvidence(implementationFingerprint value: String) -> Bool {
            value == "synthetic-live-v4" || value == "synthetic-live-combined" || preservesStreamingOwnerEvidenceOnInconclusiveRefresh(implementationFingerprint: value)
        }
        func preservesStreamingOwnerCadenceAtEOF(implementationFingerprint value: String) -> Bool {
            value == "synthetic-live-cadence" || value == "synthetic-live-combined" || preservesStreamingOwnerEvidenceOnInconclusiveRefresh(implementationFingerprint: value)
        }
        func preservesStreamingOwnerEvidenceOnInconclusiveRefresh(implementationFingerprint value: String) -> Bool {
            value == "synthetic-live-continuity" || self.allowsShortOwnerAtEOF(implementationFingerprint: value)
        }
        func allowsShortOwnerAtEOF(implementationFingerprint value: String) -> Bool { value == "synthetic-live-v5" }
        var isExperimental = true
        var computePreference = Preference.cpuOnly
    }
    var compiledModelURL: URL? = URL(fileURLWithPath: "/synthetic/model.mlmodelc")
    var profile = Profile()
    var implementationFingerprint = "synthetic-pinned-profile"
}
nonisolated struct MeetingFinalProcessingConfiguration: Equatable, Sendable {
    enum Mode: Equatable { case afterRecording, streaming }
    var speakerLabelsEnabled = true
    var speakerAttributionPolicy: Int? = 1
    var effectiveSpeakerProcessingMode = Mode.streaming
    var diarizationFingerprint = "synthetic-pinned-profile"
    var identityFingerprint: String { self.diarizationFingerprint }
}
nonisolated protocol MeetingIdlePreparedResource: Sendable {
    var configurationIdentity: String { get }
    func cleanup() async
}
@MainActor final class MeetingASRPreparedProvider {
    func cleanup() async {}
}
nonisolated struct MeetingSessionSpeaker: Sendable { let id: String; var isLocalUser = false }
nonisolated struct MeetingTranscriptSegment: Sendable {
    enum Completeness { case complete, incompleteTrack }
    let id: String; let text: String; let start: Double; let end: Double
    var completeness = Completeness.complete
}
nonisolated struct MeetingPCMTranscriptBatch: Sendable {
    var segments: [MeetingTranscriptSegment]
    var speakers: [MeetingSessionSpeaker] = []
    var isComplete = true
    var speechObservationIsFinal = true
    var speechObservationEndsRecording = false
    func mergingSpeakers(into existing: [MeetingSessionSpeaker], speakerNameFormat: String = "Speaker %lld") -> [MeetingSessionSpeaker] {
        existing + self.speakers.filter { candidate in !existing.contains { $0.id == candidate.id } }
    }
}
nonisolated enum MeetingPCMRecordingAttribution {
    static func assemble(transcript: MeetingPCMTranscriptBatch, activity: [MeetingBackendSpeakerActivity],
                         epoch: MeetingAnalysisEpochID, attemptID: UUID, duration: Double,
                         speakerNameFormat: String, confirmedLocalUserTokens: Set<MeetingBackendSpeakerToken> = [],
                         speakerAttributionPolicy: Int?) throws -> MeetingPCMTranscriptBatch {
        guard activity.allSatisfy({ $0.token.analysisEpochID == epoch && $0.end <= duration }) else { throw FixtureFailure.assembly }
        return transcript
    }
}
typealias MeetingAudioTrackID = UUID
nonisolated enum MeetingProviderOptions {
    static func resolve(_ configuration: MeetingFinalProcessingConfiguration) throws -> Int { 0 }
}
nonisolated enum MeetingModelResidencyError: Error { case unsupportedProvider, staleGrant, busy }
nonisolated enum MeetingParakeetNemotronRuntimeError: Error { case invalidPCMWindow, concurrentPCMWindow }
nonisolated enum AppLocalization { static func text(_ key: String) -> String { key } }
nonisolated final class DebugLogger: @unchecked Sendable {
    static let shared = DebugLogger()
    private let lock = NSLock()
    private var lines: [String] = []
    func info(_ text: String, source: String) { self.lock.withLock { self.lines.append(text) } }
    var messages: [String] { self.lock.withLock { self.lines } }
    func reset() { self.lock.withLock { self.lines.removeAll(keepingCapacity: false) } }
}
nonisolated enum MeetingTranscriptAssembler {
    static func applyingLocalUserTokens(to speakers: [MeetingSessionSpeaker], attemptID: UUID,
                                       tokens: Set<MeetingBackendSpeakerToken>) -> [MeetingSessionSpeaker] {
        speakers.map { source in var result = source; result.isLocalUser = !tokens.isEmpty; return result }
    }
}
nonisolated enum StreamingScopeFailure: Error { case encoder }
nonisolated final class StreamingScopeFixture: @unchecked Sendable {
    let failEncoder: Bool
    let blockEncoder: Bool
    let blockEncoderAtCall: Int?
    private var encoderReleased = false
    private var encoderWaiter: CheckedContinuation<Void, Never>?
    private let lock = NSLock()
    private var events: [String] = []
    private var encoded: [[Int]] = []
    private var encodedHistory: [[[Int]]] = []
    private var calls = 0
    nonisolated enum Response: Sendable { case matched, missing, duplicate, invalid, foreignToken, differentVoice, failure }
    let responses: [Int: Response]
    let distancesBySlot: [String: Float]
    let embeddingsByCall: [Int: [[Float]]]
    func recordClipFrames(_ frames: [[Int]]) { self.lock.withLock { self.encoded = frames; self.encodedHistory.append(frames) } }
    var encodedClipFrames: [[Int]] { self.lock.withLock { self.encoded } }
    var encodedClipFrameHistory: [[[Int]]] { self.lock.withLock { self.encodedHistory } }
    var encoderCallCount: Int { self.lock.withLock { self.calls } }
    init(failEncoder: Bool = false, blockEncoder: Bool = false, blockEncoderAtCall: Int? = nil, responses: [Int: Response] = [:],
         distancesBySlot: [String: Float] = [:], embeddingsByCall: [Int: [[Float]]] = [:]) {
        self.failEncoder = failEncoder; self.blockEncoder = blockEncoder; self.blockEncoderAtCall = blockEncoderAtCall
        self.responses = responses; self.distancesBySlot = distancesBySlot
        self.embeddingsByCall = embeddingsByCall
    }
    func profilesForCall(_ samples: [MeetingSpeakerVoiceSamples]) throws -> [MeetingSpeakerVoiceProfile] {
        let call = self.lock.withLock { self.calls += 1; return self.calls }
        let profiles = samples.map { sample in
            let distance = self.distancesBySlot[sample.token.label] ?? (sample.token.label == "slot-0" ? 0 : 1)
            let vector = syntheticVoiceVector(referenceDistance: distance)
            return MeetingSpeakerVoiceProfile(token: sample.token, embeddings: self.embeddingsByCall[call] ?? [vector, vector])
        }
        switch self.responses[call] ?? .matched {
        case .matched: return profiles
        case .missing: return []
        case .duplicate: return profiles + profiles
        case .invalid: return profiles.map { .init(token: $0.token, embeddings: [[.nan], [.nan]]) }
        case .foreignToken:
            return profiles.map { profile in
                .init(token: .init(analysisEpochID: profile.token.analysisEpochID, label: "slot-unrequested"),
                      embeddings: profile.embeddings)
            }
        case .differentVoice:
            let vector = syntheticVoiceVector(referenceDistance: 1)
            return profiles.map { .init(token: $0.token, embeddings: [vector, vector]) }
        case .failure: throw StreamingScopeFailure.encoder
        }
    }
    func waitForEncoderRelease() async {
        guard self.blockEncoder || self.blockEncoderAtCall == self.lock.withLock({ self.encodedHistory.count }) else { return }
        await withCheckedContinuation { continuation in
            let ready = self.lock.withLock {
                if self.encoderReleased { return true }
                self.encoderWaiter = continuation
                return false
            }
            if ready { continuation.resume() }
        }
    }
    func releaseEncoder() {
        let waiter = self.lock.withLock {
            self.encoderReleased = true
            let value = self.encoderWaiter; self.encoderWaiter = nil; return value
        }
        waiter?.resume()
    }
    func event(_ value: String) { self.lock.withLock { self.events.append(value) } }
    var snapshot: [String] { self.lock.withLock { self.events } }
}
nonisolated enum MeetingDiarizationDependency: Hashable { case speakerSeparation, voiceMatching }
nonisolated struct StreamingSpeakerLocatorWitness { let profile = 0; let supportsOwnerVoiceVerification = true }
@MainActor final class MeetingDiarizationModelStore {
    static let witness = MeetingDiarizationModelStore()
    var requests: [Set<MeetingDiarizationDependency>] = []
    static func shared(for profile: Int) -> MeetingDiarizationModelStore { self.witness }
    func prepare(dependencies: Set<MeetingDiarizationDependency>) async throws {
        self.requests.append(dependencies)
        if dependencies.contains(.voiceMatching) { throw StreamingScopeFailure.encoder }
    }
}
nonisolated struct StreamingPinWitness: Sendable {
    func pinnedArtifact(attemptID: UUID, configuration: String) throws -> MeetingNemotronModelArtifact? { .init() }
    func begin(attemptID: UUID) throws {}
    func end() {}
}
nonisolated struct StreamingASRWitness: MeetingParakeetASRSession {
    func transcribeWithTimings(_ samples: [Float]) async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming]) {
        (.init(text: "synthetic"), [.init(text: "synthetic", start: 0, end: Double(samples.count) / 16_000)])
    }
}
nonisolated struct StreamingFactoryWitness: MeetingNemotronDiarizerFactory {
    func makeDiarizer(epoch: MeetingAnalysisEpochID) async throws -> any MeetingNemotronDiarizerSession {
        SyntheticDiarizer(Recorder())
    }
}
private nonisolated enum FixtureFailure: Error { case assembly, observer, inference, invalid }
private nonisolated func require(_ condition: Bool, _ detail: String) throws {
    if !condition { throw NSError(domain: "PreparedStreaming", code: 1, userInfo: [NSLocalizedDescriptionKey: detail]) }
}
private nonisolated final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    private var observations: [MeetingStreamingPCMObservation] = []
    func event(_ event: String) { self.lock.withLock { self.events.append(event) } }
    func observation(_ observation: MeetingStreamingPCMObservation) { self.lock.withLock { self.observations.append(observation) } }
    var snapshot: [String] { self.lock.withLock { self.events } }
    var progress: [MeetingStreamingPCMObservation] { self.lock.withLock { self.observations } }
}
private nonisolated final class SyntheticASR: MeetingParakeetASRSession, Sendable {
    let recorder: Recorder
    let silence: Bool
    let fail: Bool
    init(_ recorder: Recorder, silence: Bool = false, fail: Bool = false) { self.recorder = recorder; self.silence = silence; self.fail = fail }
    func transcribeWithTimings(_ samples: [Float]) async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming]) {
        self.recorder.event("asr:\(samples.count)")
        if self.fail { throw FixtureFailure.inference }
        return (.init(text: self.silence ? "" : "synthetic"), self.silence ? [] : [ASRWordTiming(text: "synthetic", start: 0, end: Double(samples.count) / 16_000)])
    }
}

private actor LifecycleASR: MeetingParakeetASRSession {
    let recorder: Recorder
    let decisions: [Bool]
    let gate: StreamingScopeFixture?
    private(set) var capabilityChecks = 0
    init(_ recorder: Recorder, decisions: [Bool], gate: StreamingScopeFixture? = nil) {
        self.recorder = recorder; self.decisions = decisions; self.gate = gate
    }
    func allowsIntermediatePCMObservations() async -> Bool {
        let index = min(self.capabilityChecks, self.decisions.count - 1)
        self.capabilityChecks += 1
        return self.decisions[index]
    }
    func transcribeWithTimings(_ samples: [Float]) async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming]) {
        self.recorder.event("asr:\(samples.count)")
        if let gate { await gate.waitForEncoderRelease() }
        return (.init(text: "synthetic"), [.init(text: "synthetic", start: 0, end: Double(samples.count) / 16_000)])
    }
}
private actor SyntheticDiarizer: MeetingIncrementalNemotronDiarizerSession {
    let recorder: Recorder
    private(set) var accepted = 0
    private var retained = 0
    let invalid: Bool
    let invalidAt: Int?
    init(_ recorder: Recorder, invalid: Bool = false, invalidAt: Int? = nil) {
        self.recorder = recorder
        self.invalid = invalid
        self.invalidAt = invalidAt
    }
    func appendStreaming(_ samples: [Float], sourceStartSample: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        guard sourceStartSample == self.accepted else { throw FixtureFailure.invalid }
        self.recorder.event("dia:\(sourceStartSample):\(samples.count)")
        self.accepted += samples.count
        return self.update(final: false)
    }
    func finishStreaming(totalSamples: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        guard totalSamples == self.accepted else { throw FixtureFailure.invalid }
        self.recorder.event("finish:\(totalSamples)")
        return self.update(final: true)
    }
    func discardActivity(beforeSample: Int) async throws { self.retained = beforeSample; self.recorder.event("discard:\(beforeSample)") }
    func cleanupStreaming() async { self.recorder.event("cleanup") }
    func diarize(samples: [Float]) async throws -> [MeetingNemotronSpeakerSegment] { throw FixtureFailure.invalid }
    private func update(final: Bool) -> MeetingIncrementalDiarizationUpdate {
        let processed = self.invalid || self.accepted == self.invalidAt ? self.accepted + 1 : self.accepted
        let intervals: [MeetingNemotronSpeakerSegment] = self.accepted > self.retained
            ? [.init(slotIndex: 0, start: Double(self.retained) / 16_000, end: Double(self.accepted) / 16_000)] : []
        return .init(activity: intervals, acceptedThroughSample: self.accepted, processedThroughSample: processed,
                     retainedFromSample: self.retained, isFinal: final)
    }
}

private nonisolated final class OwnerReplayFixture: MeetingPCMReplaySource, @unchecked Sendable {
    let totalSampleCount: Int
    let ranges: [Range<Int>]
    let changesAt: Int?
    let clipped: [Range<Int>]
    let overlaps: [Range<Int>]
    let failAfterReads: Int?
    let cancelRead: Bool
    private let lock = NSLock()
    private var reads: [Range<Int>] = []
    init(frames: Int, ranges: [Range<Int>] = [], changesAt: Int? = nil, clipped: [Range<Int>] = [],
         overlaps: [Range<Int>] = [], failAfterReads: Int? = nil, cancelRead: Bool = false) {
        self.totalSampleCount = frames; self.ranges = ranges; self.changesAt = changesAt; self.clipped = clipped
        self.overlaps = overlaps; self.failAfterReads = failAfterReads; self.cancelRead = cancelRead
    }
    func signal(_ range: Range<Int>) -> [Float] {
        range.map { index in
            if self.clipped.contains(where: { $0.contains(index) }) { return 1 }
            if self.overlaps.contains(where: { $0.contains(index) }) { return 0.9 }
            if !self.ranges.isEmpty, !self.ranges.contains(where: { $0.contains(index) }) { return 0 }
            let offset: Float = self.changesAt.map { index < $0 ? 0.2 : -0.2 } ?? 0
            return offset + 0.1 * Float(sin(Double(index) * 0.031))
        }
    }
    func readSamples(in range: Range<Int>) async throws -> [Float] {
        guard range.lowerBound >= 0, range.upperBound <= self.totalSampleCount else { throw FixtureFailure.invalid }
        let count = self.lock.withLock { self.reads.append(range); return self.reads.count }
        if self.cancelRead { throw CancellationError() }
        if let failAfterReads, count > failAfterReads { throw FixtureFailure.invalid }
        return self.signal(range)
    }
    var requests: [Range<Int>] { self.lock.withLock { self.reads } }
}

private actor NativeBoundaryOwnerDiarizer: MeetingIncrementalNemotronDiarizerSession {
    private var accepted = 0
    private var scoredFrames = 0
    private var retained = 0
    private var intervals = MeetingFast32SpeakerIntervals(speakerCount: 8)
    func appendStreaming(_ samples: [Float], sourceStartSample: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        guard sourceStartSample == accepted else { throw FixtureFailure.invalid }
        accepted += samples.count
        return try update(final: false)
    }
    func finishStreaming(totalSamples: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        guard totalSamples == accepted else { throw FixtureFailure.invalid }
        return try update(final: true)
    }
    func discardActivity(beforeSample: Int) async throws {
        guard beforeSample >= retained else { throw FixtureFailure.invalid }
        retained = beforeSample
        intervals.discard(beforeFrame: beforeSample / 160)
    }
    func cleanupStreaming() async {}
    func diarize(samples: [Float]) async throws -> [MeetingNemotronSpeakerSegment] { throw FixtureFailure.invalid }
    private func update(final: Bool) throws -> MeetingIncrementalDiarizationUpdate {
        let frames = final ? accepted / 160 : accepted / 163_840 * 1_024
        let probabilities = (scoredFrames..<frames).flatMap { frame in (0..<8).map { slot -> Float in
            slot == 0 || (slot == 1 && (1_005..<1_060).contains(frame)) ? 0.9 : 0.1
        } }
        try intervals.append(probabilities: probabilities, frameCount: frames - scoredFrames)
        scoredFrames = frames
        let duration = Double(frames) / 100
        if final { _ = intervals.finish(duration: duration) }
        return .init(activity: intervals.snapshot(duration: duration, startingAt: Double(retained) / 16_000),
            acceptedThroughSample: accepted, processedThroughSample: frames * 160,
            retainedFromSample: retained, isFinal: final)
    }
}

private actor LaggedOwnerDiarizer: MeetingIncrementalNemotronDiarizerSession {
    private var accepted = 0
    let voice: Range<Double>
    init(voice: Range<Double> = 12.0..<19.0) { self.voice = voice }
    func appendStreaming(_ samples: [Float], sourceStartSample: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        guard sourceStartSample == accepted, samples.count <= 16_000 else { throw FixtureFailure.invalid }
        accepted += samples.count
        return update(final: false)
    }
    func finishStreaming(totalSamples: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        guard totalSamples == accepted else { throw FixtureFailure.invalid }
        return update(final: true)
    }
    func discardActivity(beforeSample: Int) async throws {}
    func cleanupStreaming() async {}
    func diarize(samples: [Float]) async throws -> [MeetingNemotronSpeakerSegment] { throw FixtureFailure.invalid }
    private func update(final: Bool) -> MeetingIncrementalDiarizationUpdate {
        let processed = final ? accepted : accepted / 163_840 * 163_840
        let end = min(voice.upperBound, Double(processed) / 16_000)
        let rows: [MeetingNemotronSpeakerSegment] = end > voice.lowerBound
            ? [.init(slotIndex: 0, start: voice.lowerBound, end: end)] : []
        return .init(activity: rows, acceptedThroughSample: accepted, processedThroughSample: processed,
            retainedFromSample: 0, isFinal: final)
    }
}

// This witness supplies native slot intervals only. The actual prepared adapter owns
// admission, bounded PCM, cache replacement, verification and progress publication.
private actor ScheduledOwnerDiarizer: MeetingIncrementalNemotronDiarizerSession {
    let rows: [MeetingNemotronSpeakerSegment]
    private var accepted = 0
    private var retained = 0
    init(_ rows: [MeetingNemotronSpeakerSegment]) { self.rows = rows }
    func appendStreaming(_ samples: [Float], sourceStartSample: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        guard sourceStartSample == accepted else { throw FixtureFailure.invalid }
        accepted += samples.count
        return update(final: false)
    }
    func finishStreaming(totalSamples: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        guard totalSamples == accepted else { throw FixtureFailure.invalid }
        return update(final: true)
    }
    func discardActivity(beforeSample: Int) async throws { retained = beforeSample }
    func cleanupStreaming() async {}
    func diarize(samples: [Float]) async throws -> [MeetingNemotronSpeakerSegment] { throw FixtureFailure.invalid }
    private func update(final: Bool) -> MeetingIncrementalDiarizationUpdate {
        let end = Double(accepted) / 16_000
        let floor = Double(retained) / 16_000
        let activity = rows.compactMap { row -> MeetingNemotronSpeakerSegment? in
            let start = max(floor, row.start), finish = min(end, row.end)
            return finish > start ? .init(slotIndex: row.slotIndex, start: start, end: finish) : nil
        }
        return .init(activity: activity, acceptedThroughSample: accepted, processedThroughSample: accepted,
            retainedFromSample: retained, isFinal: final)
    }
}

// A bounded native-scoring lag can first expose a due owner update at EOF. It also
// permits a newly eligible rival to enter the actual complete candidate cache at Stop.
private actor EOFDeferredOwnerDiarizer: MeetingIncrementalNemotronDiarizerSession {
    let rows: [MeetingNemotronSpeakerSegment]
    let liveThrough: Int
    let recorder: Recorder
    private var accepted = 0
    private var retained = 0
    init(_ rows: [MeetingNemotronSpeakerSegment], liveThrough: Int, recorder: Recorder = Recorder()) {
        self.rows = rows; self.liveThrough = liveThrough; self.recorder = recorder
    }
    func appendStreaming(_ samples: [Float], sourceStartSample: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        guard sourceStartSample == accepted else { throw FixtureFailure.invalid }
        accepted += samples.count
        return update(final: false)
    }
    func finishStreaming(totalSamples: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        guard totalSamples == accepted else { throw FixtureFailure.invalid }
        return update(final: true)
    }
    func discardActivity(beforeSample: Int) async throws { retained = beforeSample }
    func cleanupStreaming() async { recorder.event("cleanup") }
    func diarize(samples: [Float]) async throws -> [MeetingNemotronSpeakerSegment] { throw FixtureFailure.invalid }
    private func update(final: Bool) -> MeetingIncrementalDiarizationUpdate {
        let through = final ? accepted : min(accepted, liveThrough)
        let end = Double(through) / 16_000, floor = Double(retained) / 16_000
        let activity = rows.compactMap { row -> MeetingNemotronSpeakerSegment? in
            let start = max(floor, row.start), finish = min(end, row.end)
            return finish > start ? .init(slotIndex: row.slotIndex, start: start, end: finish) : nil
        }
        return .init(activity: activity, acceptedThroughSample: accepted, processedThroughSample: through,
            retainedFromSample: retained, isFinal: final)
    }
}

/// Reentrant inference witness exposes overlap if the production gate releases early.
private actor NativeAdmissionProbe: MeetingParakeetASRSession {
    private var active = 0
    private var maximumActive = 0
    private var calls = 0
    private var held = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func transcribeWithTimings(_ samples: [Float]) async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming]) {
        active += 1; calls += 1; maximumActive = max(maximumActive, active)
        defer { active -= 1 }
        if held { await withCheckedContinuation { releaseWaiter = $0 } }
        for _ in 0..<20 { await Task.yield() }
        if samples.first == -1 { throw FixtureFailure.inference }
        return (.init(text: "synthetic"), [])
    }

    func hold() { held = true }
    func release() { held = false; releaseWaiter?.resume(); releaseWaiter = nil }
    var counts: (calls: Int, maximumActive: Int) { (calls, maximumActive) }
}

@main struct MeetingPreparedStreamingRuntimeTests {
    /// Waits for work outside the calling task. A fixed number of yields can run out before a busy machine has
    /// started that work, so this waits by time, and the limit only ends a hang.
    private static func waitUntil(_ isDone: () async -> Bool) async throws {
        for _ in 0..<30_000 {
            if await isDone() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private nonisolated static func make(_ recorder: Recorder, silence: Bool = false, fail: Bool = false, invalid: Bool = false,
                                refuseProgress: Bool = false) -> MeetingPreparedStreamingRuntime {
        MeetingPreparedStreamingRuntime(runtime: .init(), asr: SyntheticASR(recorder, silence: silence, fail: fail),
            diarizer: SyntheticDiarizer(recorder, invalid: invalid), trackID: UUID(), attemptID: UUID(),
            configuration: .init(), speakerNameFormat: "Speaker %lld", onProgress: {
                recorder.observation($0)
                recorder.event("progress:\($0.acceptedThroughSample)")
                if refuseProgress { throw FixtureFailure.observer }
            })
    }
    /// Runs the production prepared adapter and progressive ASR loop, with inert inference.
    /// Native recognition quality and the diarizer's 200 ms activity floor are separate tests.
    private static func shortAndEmptyFinalizationMatrix() async throws {
        let emptyRecorder = Recorder(), empty = make(emptyRecorder)
        let emptyFinal = try await empty.finishStreaming()
        try require(emptyFinal.isFinal && emptyFinal.acceptedThroughSample == 0
            && emptyFinal.processedThroughSample == 0 && emptyFinal.activity.isEmpty
            && emptyFinal.batch.segments.isEmpty, "No-input Stop finishes without inventing activity or words")
        try empty.requireFinished()
        await empty.cleanup()
        for frames in [1, 47, 48, 159, 160, 255, 400, 16_000, 48_000, 80_000, 320_000] {
            for silence in [false, true] {
                let recorder = Recorder(), runtime = make(recorder, silence: silence)
                let input = Array(repeating: Float(0), count: frames)
                let result = try await runtime.recognize(window: .fixture(samples: input, final: true), offset: 0, preview: nil)
                try require(result.acceptedThroughSample == frames && result.processedThroughSample == frames
                    && result.asrStableThroughSample == frames, "Short Stop dropped physical source samples: \(frames)")
                try require(result.batch.segments.isEmpty == silence, "Silence cannot manufacture timed words")
                try require(result.sealedEmptyASRRange == (silence ? 0..<frames : nil),
                    "Only a complete sealed empty decoder result can declare the exact source interval")
                let final = try await runtime.finishStreaming()
                try require(final.isFinal && final.acceptedThroughSample == frames
                    && final.asrStableThroughSample == frames, "Finish must preserve exact source length: \(frames)")
                try require(recorder.snapshot.filter { $0 == "finish:\(frames)" }.count == 1,
                            "Each short capture flushes its speaker tail exactly once")
                try runtime.requireFinished()
                await runtime.cleanup()
            }
        }
        print("PASS empty Stop and 22 short/full-window silence/speech adapter cases")
    }

    private static func speakerFlushDuringFinalASR() async throws {
        // Freeze ASR before it can return. The single-source speaker flush must finish
        // on its own, without changing the live observation or acknowledging any words.
        for (atStop, emptyMarker, shared) in [(true, false, false), (true, true, false),
                                              (false, false, false), (true, false, true)] {
            let recorder = Recorder(), gate = StreamingScopeFixture(blockEncoder: true)
            let asr = LifecycleASR(recorder, decisions: [false], gate: gate)
            let beside = MeetingDiarizerBesideRecognition(SyntheticDiarizer(recorder), maximumLag: 0)
            let runtime = MeetingPreparedStreamingRuntime(
                runtime: .init(),
                asr: asr,
                diarizer: beside,
                trackID: UUID(),
                attemptID: UUID(),
                configuration: .init(),
                speakerNameFormat: "Speaker %lld",
                inferenceGate: shared ? MeetingStreamingInferenceGate() : nil,
                onProgress: { recorder.observation($0) }
            )
            let window = MeetingPCMProgressiveWindow.fixture(samples: [0.1, 0.2, 0.3], final: !atStop)
            if atStop, !emptyMarker { window.fixtureEndRecording() }
            let operation = Task { try await runtime.recognize(window: window, offset: 0, preview: nil) }
            if emptyMarker {
                try await self.waitUntil { await asr.capabilityChecks == 1 }
                try require(recorder.snapshot == ["dia:0:3"], "Live PCM must not trigger a speaker flush")
                window.fixtureEndRecording()
            }
            let overlap = atStop && !shared
            try await self.waitUntil {
                recorder.snapshot.contains("asr:3") && (!overlap || recorder.snapshot.contains("finish:3"))
            }
            let during = recorder.snapshot
            gate.releaseEncoder()
            let recognized = try await operation.value
            try require(during.contains("asr:3") && during.contains("finish:3") == overlap,
                        "Only the last single-source window can flush while ASR is busy: \(during)")
            try require(!recognized.isFinal && recognized.asrStableThroughSample == 3
                && recorder.progress.count == 1 && !recorder.progress[0].isFinal,
                "The early flush cannot publish final activity or duplicate PCM")
            try await runtime.discardActivity(beforeSample: 1)
            let final = try await runtime.finishStreaming()
            try require(final.isFinal && final.retainedFromSample == 1 && final.processedThroughSample == 3
                && final.activity.first?.start == 1.0 / 16_000 && final.activity.first?.end == 3.0 / 16_000,
                "The consumed prefix must never reappear in the final speaker result")
            try runtime.requireFinished()
            await runtime.cleanup()
            try require(recorder.snapshot.filter { $0 == "finish:3" }.count == 1
                && recorder.snapshot.filter { $0 == "dia:0:3" }.count == 1 && recorder.snapshot.last == "cleanup",
                "Every sample and the terminal step must reach the speaker model exactly once")
        }
        print("PASS speaker flush during gated final ASR, empty Stop marker, intermediate window and shared admission")
    }

    private static func speakerPrefixDuringFullASR() async throws {
        let prefix = (0..<16_000).map { Float($0) / 32_000 }
        let recorder = Recorder(), native = SyntheticDiarizer(recorder)
        let beside = MeetingDiarizerBesideRecognition(native)
        let short = Array(prefix.dropLast())
        try require(!(await beside.offerLivePrefix(short, sourceStartSample: 0)), "Only borrow a full owner slice")
        try require(!(await beside.offerLivePrefix(prefix, sourceStartSample: 1)), "Reject a discontinuous offer")
        try require(await beside.offerLivePrefix(prefix, sourceStartSample: 0), "Idle worker takes the exact prefix")
        try await self.waitUntil { await beside.isIdle }
        try require(!(await beside.offerLivePrefix(prefix, sourceStartSample: 0)), "One loan at a time")
        try require(!(await beside.offerFinalTail(prefix, sourceStartSample: 0)), "The same input cannot also be EOF")
        do {
            try await beside.startFinishing(totalSamples: 0)
            throw FixtureFailure.invalid
        } catch MeetingIncrementalDiarizationError.nonContiguousInput {}
        do {
            try await beside.discardActivity(beforeSample: 1)
            throw FixtureFailure.invalid
        } catch MeetingIncrementalDiarizationError.invalidWatermark {}
        for mismatch in [short, prefix + [0], [-Float.zero] + Array(prefix.dropFirst())] {
            do {
                _ = try await beside.appendStreaming(Array(mismatch), sourceStartSample: 0)
                throw FixtureFailure.invalid
            } catch MeetingIncrementalDiarizationError.invalidInput {}
        }
        try require(recorder.snapshot == ["dia:0:16000"], "An unconfirmed slice can neither publish nor flush")
        let first = try await beside.appendStreaming(prefix, sourceStartSample: 0)
        try require(first.acceptedThroughSample == prefix.count && !first.isFinal && first.processedThroughSample == 0
            && first.activity.isEmpty, "The acknowledgement must not publish the loan's own score")
        _ = try await beside.appendStreaming([0.1, 0.2, 0.3], sourceStartSample: prefix.count)
        let final = try await beside.finishStreaming(totalSamples: 16_003)
        try require(final.isFinal && final.processedThroughSample == 16_003 &&
            recorder.snapshot == ["dia:0:16000", "dia:16000:3", "finish:16003"], "Contiguous native PCM, no double feed or early finish")
        await beside.cleanupStreaming()
        try require(!(await beside.offerLivePrefix(prefix, sourceStartSample: 16_003)), "Closed workers cannot take new PCM")
        let busy = MeetingDiarizerBesideRecognition(SyntheticDiarizer(Recorder()), maximumLag: 15_999)
        try require(!(await busy.offerLivePrefix(prefix, sourceStartSample: 0)), "A loan may not increase the lag budget")
        await busy.cleanupStreaming()

        let bad = Recorder()
        let failed = MeetingDiarizerBesideRecognition(SyntheticDiarizer(bad, invalid: true))
        try require(await failed.offerLivePrefix(prefix, sourceStartSample: 0), "Exercise invalid native result")
        try await self.waitUntil { await failed.isIdle }
        _ = try await failed.appendStreaming(prefix, sourceStartSample: 0)
        do {
            _ = try await failed.finishStreaming(totalSamples: prefix.count)
            throw FixtureFailure.invalid
        } catch MeetingIncrementalDiarizationError.invalidWatermark {}
        await failed.cleanupStreaming()
        try require(bad.snapshot == ["dia:0:16000", "cleanup"], "An invalid score fails the attempt without native retry")
        print("PASS live speaker prefix, exact PCM acknowledgement, no premature EOF, lag and failure boundaries")
    }

    /// Keep the first ASR call suspended across the full fast speaker step.
    /// Even an invalid result must not take the successor's text with it.
    private static func stopAfterLivePrefix() async throws {
        for (count, invalid) in [(16_000, false), (16_000, true), (48_000, false), (48_000, true)] {
            let recorder = Recorder(), gate = StreamingScopeFixture(blockEncoder: true)
            let asr = LifecycleASR(recorder, decisions: [false], gate: gate)
            let beside = MeetingDiarizerBesideRecognition(SyntheticDiarizer(recorder, invalidAt: invalid ? 336_000 : nil))
            let runtime = MeetingPreparedStreamingRuntime(
                runtime: .init(),
                asr: asr,
                diarizer: beside,
                trackID: UUID(),
                attemptID: UUID(),
                configuration: .init(),
                speakerNameFormat: "Speaker %lld",
                collectOwnerEvidence: true,
                useAdaptiveOwnerEvidence: true,
                onProgress: { recorder.observation($0) }
            )
            let audio = [Float](repeating: 0.1, count: 320_000)
            let first = MeetingPCMProgressiveWindow.fixture(samples: audio, final: true, pauseEndpointSilenceFrames: 12_288)
            let pending = Task { try await runtime.recognize(window: first, offset: 0, preview: nil) }
            try await self.waitUntil { recorder.snapshot.contains("asr:320000") }
            try await self.waitUntil { await beside.isIdle }
            let next = MeetingPCMProgressiveWindow.fixture(samples: Array(audio.prefix(count)), pauseEndpointSilenceFrames: 12_288)
            let offer = first.successorOffer(from: next, start: 320_000)
            await offer?()
            try await self.waitUntil { await beside.isIdle }
            let early = recorder.snapshot
            next.fixtureEndRecording()
            gate.releaseEncoder()
            let initial = try await pending.value
            try require(offer != nil && early.last == "dia:320000:16000" && initial.asrStableThroughSample == 320_000,
                "The native prefix must run inside the first ASR call without sealing the successor")
            try await runtime.recordWindowProcessing(.init(
                sourceStartSample: 0,
                sourceFrameCount: 320_000,
                chargedPendingFrames: count,
                maximumPendingFrames: 960_000
            ))
            let last = try await runtime.recognize(window: next, offset: 20, preview: nil)
            let total = 320_000 + count
            try require(last.asrStableThroughSample == total && last.acceptedThroughSample == total
                && !last.batch.segments.isEmpty && !last.isFinal, "The final words must reach the checkpoint even on failure")
            if count == 16_000 || invalid {
                try require(last.processedThroughSample == 320_000, "Do not show the score on its own acknowledgement")
            }
            do {
                try await runtime.recordWindowProcessing(.init(
                    sourceStartSample: 320_000,
                    sourceFrameCount: count,
                    chargedPendingFrames: 0,
                    maximumPendingFrames: 960_000
                ))
                try require(!invalid, "The protected checkpoint must surface the failed speaker step")
                let final = try await runtime.finishStreaming()
                try require(final.isFinal && final.processedThroughSample == total, "Finish must include every sample")
                try runtime.requireFinished()
            } catch MeetingIncrementalDiarizationError.invalidWatermark where invalid {
                try require(!recorder.snapshot.contains("finish:\(total)"), "Failed native work cannot be retried or flushed")
            }
            await runtime.cleanup()
            try require(recorder.snapshot.filter { $0 == "dia:320000:16000" }.count == 1 && recorder.snapshot.last == "cleanup",
                "The loan is scored once and cleanup joins it")
        }
        print("PASS 21 and 23 second Stop during ASR, prior evidence, final words and early native failure")
    }

    static func main() async throws {
        try await speakerPrefixDuringFullASR()
        try await stopAfterLivePrefix()
        try await multipleSourceScopeAndNativeAdmission()
        try await speakerFlushDuringFinalASR()
        try await integerClockOwnsTranscriptOffsets()
        try await shortAndEmptyFinalizationMatrix()
        try await asyncNonSpeechAdmission()
        try await lifecyclePreviewAdmission()
        try await streamingPreviewDoesNotRepeatSealedPrivacy()
        try await completedWindowPacingFeedback()
        try await invalidWindowCompletionFeedback()
        let r = Recorder(); let s = make(r)
        let w = MeetingPCMProgressiveWindow.fixture()
        let task = Task { try await s.recognize(window: w, offset: 0, preview: nil) }
        w.fixtureAppend([0, 0], final: false)
        while r.snapshot.count < 3 { await Task.yield() }
        w.fixtureAppend([0, 0, 0], final: true)
        let first = try await task.value
        try require(r.snapshot == ["dia:0:2", "progress:2", "asr:2", "dia:2:3", "progress:5", "asr:5"], "Each exact PCM delta must reach one persistent diarizer before its ASR prefix")
        try require(first.asrStableThroughSample == 5 && first.acceptedThroughSample == 5 && !first.isFinal,
                    "Sealed ASR source coverage is exact, independently of speaker finalization")
        try require(first.batch.segments.first?.id == "0:0" && first.batch.segments.first?.end == 5.0 / 16_000,
                    "Native word identity and time must leave the adapter unchanged")
        try require(r.progress.allSatisfy { $0.batch.segments.isEmpty && $0.asrStableThroughSample == nil && $0.sealedEmptyASRRange == nil },
                    "Progress callbacks contain no transcript and cannot advance the ASR watermark")
        try await s.discardActivity(beforeSample: 3)
        try await s.recordWindowProcessing(.init(sourceStartSample: 0, sourceFrameCount: 5,
            chargedPendingFrames: 0, maximumPendingFrames: 960_000))
        let second = try await s.recognize(window: .fixture(samples: [0, 0, 0], final: true), offset: 5.0 / 16_000, preview: nil)
        try require(second.batch.segments.first?.id == "5:0", "Different physical windows retain unique ASR-native word IDs")
        try require(second.activity.allSatisfy { $0.token.analysisEpochID.ordinal == 0 && $0.start == 3.0 / 16_000 }, "One global speaker epoch and acknowledged retained floor survive multiple windows")
        let final = try await s.finishStreaming(); try s.requireFinished()
        try require(final.isFinal && final.processedThroughSample == 8 && final.asrStableThroughSample == 8,
                    "Finish flushes the one physical tail and exposes the exact final watermark")
        do { _ = try await s.finishStreaming(); throw FixtureFailure.invalid } catch MeetingIncrementalDiarizationError.alreadyFinished {}
        await s.cleanup()
        do { _ = try await s.recognize(window: .fixture(), offset: 0, preview: nil); throw FixtureFailure.invalid } catch MeetingIncrementalDiarizationError.closed {}
        print("PASS contiguous deltas, stable IDs, metadata-only progress, retention and exactly-once flush")

        let silenceR = Recorder(); let silent = make(silenceR, silence: true)
        let silentResult = try await silent.recognize(window: .fixture(samples: [0, 0], final: true), offset: 0, preview: nil)
        try require(silentResult.batch.segments.isEmpty && silentResult.asrStableThroughSample == 2, "A sealed silence window advances ASR coverage without inventing words")
        _ = try await silent.finishStreaming(); await silent.cleanup()
        print("PASS sealed silence coverage")

        let gapR = Recorder(); let gap = make(gapR)
        do { _ = try await gap.recognize(window: .fixture(samples: [0], final: true), offset: 1, preview: nil); throw FixtureFailure.invalid }
        catch MeetingIncrementalDiarizationError.nonContiguousInput {}
        try require(gapR.snapshot.isEmpty, "A timeline gap must fail before native inference")
        await gap.cleanup()
        print("PASS timeline discontinuity refuses inference")

        let invalidR = Recorder(); let invalid = make(invalidR, invalid: true)
        do { _ = try await invalid.recognize(window: .fixture(samples: [0], final: true), offset: 0, preview: nil); throw FixtureFailure.invalid }
        catch MeetingIncrementalDiarizationError.invalidWatermark {}
        try require(invalidR.progress.isEmpty && !invalidR.snapshot.contains("asr:1"), "Invalid acoustic coverage cannot be published or sent onward as accepted speech")
        await invalid.cleanup()
        print("PASS invalid watermark fails closed")

        let refusedR = Recorder(); let refused = make(refusedR, refuseProgress: true)
        do { _ = try await refused.recognize(window: .fixture(samples: [0], final: true), offset: 0, preview: nil); throw FixtureFailure.invalid }
        catch FixtureFailure.observer {}
        try require(!refusedR.snapshot.contains("asr:1"), "A refused publication must not start subsequent ASR")
        await refused.cleanup()
        let failedR = Recorder(); let failed = make(failedR, fail: true)
        do { _ = try await failed.recognize(window: .fixture(samples: [0], final: true), offset: 0, preview: nil); throw FixtureFailure.invalid }
        catch FixtureFailure.inference {}
        do { try failed.requireFinished(); throw FixtureFailure.invalid } catch MeetingStreamingPCMControllerError.invalidScope {}
        await failed.cleanup()
        print("PASS progress and inference errors propagate without replay")

        let cancelledR = Recorder(); let cancelled = make(cancelledR)
        let waiting = Task { try await cancelled.recognize(window: .fixture(), offset: 0, preview: nil) }
        await Task.yield(); waiting.cancel()
        do { _ = try await waiting.value; throw FixtureFailure.invalid } catch is CancellationError {}
        await cancelled.cleanup()
        try require(cancelledR.snapshot == ["cleanup"], "Cancellation joins the blocked source before model cleanup")
        print("PASS blocked-source cancellation joins")

        let concurrentR = Recorder(); let concurrent = make(concurrentR)
        let blocked = MeetingPCMProgressiveWindow.fixture()
        let firstCall = Task { try await concurrent.recognize(window: blocked, offset: 0, preview: nil) }
        blocked.fixtureAppend([0], final: false)
        while concurrentR.snapshot.count < 3 { await Task.yield() }
        do { _ = try await concurrent.finishStreaming(); throw FixtureFailure.invalid }
        catch MeetingIncrementalDiarizationError.concurrentOperation {}
        firstCall.cancel(); do { _ = try await firstCall.value; throw FixtureFailure.invalid } catch is CancellationError {}
        await concurrent.cleanup()
        print("PASS concurrent command admission refuses overlapping native ownership")
        try MeetingParakeetNemotronRuntime.validateStreamingSelection(artifact: .init(), configuration: .init())
        for variant in 0..<6 {
            var artifact = MeetingNemotronModelArtifact()
            var configuration = MeetingFinalProcessingConfiguration()
            switch variant {
            case 0: artifact.compiledModelURL = nil
            case 1: artifact.profile.isExperimental = false
            case 2: artifact.profile.computePreference = .devicePreferred
            case 3: configuration.effectiveSpeakerProcessingMode = .afterRecording
            case 4: configuration.diarizationFingerprint = "changed-artifact"
            default: configuration.speakerLabelsEnabled = false
            }
            do {
                try MeetingParakeetNemotronRuntime.validateStreamingSelection(artifact: artifact, configuration: configuration)
                throw FixtureFailure.invalid
            } catch MeetingModelResidencyError.staleGrant {}
        }
        print("PASS pinned streaming profile admission refuses mismatched artifacts, policies and modes")
        try ownerEvidenceBoundsAndQuality()
        try await adaptiveOwnerEvidence()
        try await ownerScopeRetiresModelsBeforeEncoder()
        try await adoptedPairRetiresModelsBeforeEncoder()
        try await optionalOwnerPreflightAndCancellation()
        try await liveOwnerBeforeStopAndJoinedCancellation()
        try await v4ProductionScopeRoutingAndShortAbstention()
        try await v4MatureCacheSurvivesSilenceAndUnchangedEOF()
        try await v4CachedMetadataAndShortCompetitors()
        try await v4ReplacementRevocationAndBoundedCache()
        try await v4JoinedCancellation()
        try await ownerEOFCadenceProductionRoute()
        try ownerEOFCadenceExactBoundaries()
        try await ownerEOFFirstEligibility()
        try await ownerEOFDueEvidenceRevokes()
        try await ownerEOFCancellationJoins()
        try await combinedOwnerEOFFirstEligibility()
        try await ownerEOFDueEvidenceRevokes(policy: .streamingV4)
        try await ownerEOFCancellationJoins(policy: .streamingV4)
        try await v4IncompleteRivalBlocksUntilValidReplacement()
        try await unavailableRefreshPreservesMeasuredOwner()
        try await inconclusiveMeasuredRefreshRetainsFullProof()
        try await continuityProductionRecipeAndMeasuredRival()
        try await ownerEOFCancellationJoins(policy: .streamingV4, preserveUnavailableEvidence: true)
        try await v5ShortOwnerProductionRoute()
        try await v5OwnerFinalBoundaries()
        try await v5TwoSourcesAndCancellation()
        print("45 prepared streaming runtime contract groups passed")
    }

    private nonisolated static var ownerDecisionLines: [String] {
        DebugLogger.shared.messages.filter { $0.contains("owner_verification_detail=completed") }
    }
    private nonisolated static func diagnosticInteger(_ line: String, field: String) -> Int? {
        line.split(separator: " ").first { $0.hasPrefix(field + "=") }
            .flatMap { Int($0.dropFirst(field.count + 1)) }
    }
    private nonisolated static func v4Adapter(scope: StreamingScopeFixture, recorder: Recorder,
        diarizer: any MeetingIncrementalNemotronDiarizerSession, trackID: UUID = UUID(), silentASR: Bool = false
    ) -> MeetingPreparedStreamingRuntime {
        MeetingPreparedStreamingRuntime(runtime: .init(scope: scope), asr: SyntheticASR(Recorder(), silence: silentASR),
            diarizer: diarizer, trackID: trackID, attemptID: UUID(), configuration: .init(),
            speakerNameFormat: "Speaker %lld", collectOwnerEvidence: true, useAdaptiveOwnerEvidence: true,
            verifyOwnerDuringCapture: true, ownerVerificationPolicy: .streamingV4,
            onProgress: { recorder.observation($0) })
    }

    private nonisolated static func ownerAdapter(scope: StreamingScopeFixture, recorder: Recorder,
        diarizer: any MeetingIncrementalNemotronDiarizerSession, trackID: UUID = UUID(),
        policy: MeetingOwnerVoiceVerifier.Policy = .streamingV2,
        preserveUnavailableEvidence: Bool = false, allowShortAtEOF: Bool = false
    ) -> MeetingPreparedStreamingRuntime {
        MeetingPreparedStreamingRuntime(runtime: .init(scope: scope), asr: SyntheticASR(Recorder()),
            diarizer: diarizer, trackID: trackID, attemptID: UUID(), configuration: .init(),
            speakerNameFormat: "Speaker %lld", collectOwnerEvidence: true, useAdaptiveOwnerEvidence: true,
            verifyOwnerDuringCapture: true, ownerVerificationPolicy: policy, preserveOwnerCadenceAtEOF: true,
            preserveOwnerEvidenceOnInconclusiveRefresh: preserveUnavailableEvidence,
            allowShortOwnerAtEOF: allowShortAtEOF,
            onProgress: { recorder.observation($0) })
    }
    @discardableResult private nonisolated static func recognizeOwnerRange(
        _ runtime: MeetingPreparedStreamingRuntime, source: OwnerReplayFixture, range: Range<Int>
    ) async throws -> MeetingStreamingPCMObservation {
        let result = try await runtime.recognize(window: .fixture(samples: source.signal(range), final: true),
            offset: Double(range.lowerBound) / 16_000, preview: nil)
        try await runtime.recordWindowProcessing(.init(sourceStartSample: range.lowerBound,
            sourceFrameCount: range.count, chargedPendingFrames: 0, maximumPendingFrames: 960_000))
        return result
    }

    private nonisolated static func v5ShortOwnerProductionRoute() async throws {
        let good = [syntheticVoiceVector(referenceDistance: 0.10), syntheticVoiceVector(referenceDistance: 0.15)]
        let closeButRejected = [good[0], syntheticVoiceVector(referenceDistance: 0.30)]
        let mixed = [good[0], syntheticVoiceVector(referenceDistance: 1)]
        let cases: [(StreamingScopeFixture.Response, [[Float]], Bool)] = [
            (.matched, good, true), (.matched, closeButRejected, false), (.matched, mixed, false),
            (.matched, [good[0], good[0]], false), (.differentVoice, good, false), (.duplicate, good, false),
            (.invalid, good, false), (.missing, good, false), (.foreignToken, good, false), (.failure, good, false)
        ]
        for (response, vectors, confirmed) in cases {
            DebugLogger.shared.reset()
            let scope = StreamingScopeFixture(responses: [1: response], embeddingsByCall: [1: vectors])
            let runtime = MeetingParakeetNemotronRuntime(scope: scope), recorder = Recorder(), track = UUID()
            let config = MeetingFinalProcessingConfiguration(diarizationFingerprint: "synthetic-live-v5")
            let controller = MeetingStreamingPCMController.deferred { body in
                try await runtime.withPreparedStreamingPCM(trackID: track, attemptID: UUID(), configuration: config,
                    onProgress: { recorder.observation($0) }, body: body)
            }
            let source = OwnerReplayFixture(frames: 128_000)
            let live = try await controller.recognize(window: .fixture(samples: source.signal(0..<128_000), final: true), offset: 0)
            try require(scope.encoderCallCount == 0 && live.confirmedLocalUserTokens == [] && !live.batch.segments.isEmpty,
                "A lone short voice waits for final activity. Its transcript still flows before Stop.")
            let result = try await controller.finishStreaming()
            let token = MeetingBackendSpeakerToken(analysisEpochID: .init(trackID: track, ordinal: 0), label: "slot-0")
            try require(result.confirmedLocalUserTokens == (confirmed ? [token] : [])
                && recorder.progress.allSatisfy { $0.confirmedLocalUserTokens == [] },
                "Only a complete, distinct and strictly matched pair can confirm at EOF")
            let events = scope.snapshot
            try require(events.filter { $0 == "voice-graph-prepared" }.count == 1
                && (events.firstIndex(of: "voice-graph-prepared") ?? events.count) < (events.firstIndex(of: "voice-encode") ?? 0),
                "Join the cold graph before the single final encode")
            try require(scope.encodedClipFrameHistory == [[[61_440, 61_440]]] && result.acceptedThroughSample == 128_000
                && result.processedThroughSample == 128_000 && result.asrStableThroughSample == 128_000,
                "One encoding consumes both disjoint halves including the final quality block, preserving coverage")
            if confirmed {
                try require(ownerDecisionLines.count == 1 && ownerDecisionLines[0].contains("policy=streamingV5Short")
                    && ownerDecisionLines[0].contains("outcome=confirmed"), "The diagnostic must report the actual strict policy")
            }
        }
        print("PASS V5 single short voice at EOF, strict distances, mixed/foreign/invalid/duplicate/failed results and one encode")
    }

    private nonisolated static func v5OwnerFinalBoundaries() async throws {
        let frames = 180_800
        let source = OwnerReplayFixture(frames: frames)
        for v5 in [false, true] {
            let scope = StreamingScopeFixture()
            let adapter = ownerAdapter(scope: scope, recorder: Recorder(),
                diarizer: LaggedOwnerDiarizer(voice: 0..<11.30), policy: .streamingV4,
                preserveUnavailableEvidence: true, allowShortAtEOF: v5)
            let live = try await recognizeOwnerRange(adapter, source: source, range: 0..<frames)
            let result = try await adapter.finishStreaming()
            try require(live.confirmedLocalUserTokens == [] && result.confirmedLocalUserTokens?.count == (v5 ? 1 : 0)
                && scope.encodedClipFrameHistory == (v5 ? [[[80_000, 80_000]]] : [[[76_000, 76_000]]]),
                "A first full pair at EOF must be measured in V5. V4's last 9.5s measurement stays frozen.")
            try require(result.acceptedThroughSample == frames && result.processedThroughSample == frames
                && result.asrStableThroughSample == frames, "The 11.30s source must be completely sealed")
            await adapter.cleanup()
        }
        for rival in [false, true] {
            let scope = StreamingScopeFixture(embeddingsByCall: [1: [syntheticVoiceVector(), syntheticVoiceVector(referenceDistance: 0.10)]])
            let rows: [MeetingNemotronSpeakerSegment] = [.init(slotIndex: 0, start: 0, end: 9),
                .init(slotIndex: 1, start: 0.4, end: 0.8)]
            let adapter = ownerAdapter(scope: scope, recorder: Recorder(),
                diarizer: ScheduledOwnerDiarizer(rival ? rows : [rows[0]]), policy: .streamingV4,
                preserveUnavailableEvidence: true, allowShortAtEOF: true)
            let audio = rival ? source : OwnerReplayFixture(frames: frames, ranges: [0..<1])
            _ = try await recognizeOwnerRange(adapter, source: audio, range: 0..<frames)
            try await adapter.discardActivity(beforeSample: frames)
            let result = try await adapter.finishStreaming()
            try require(result.confirmedLocalUserTokens == [] && scope.encoderCallCount == (rival ? 1 : 0),
                "Silence and an already discarded brief overlapping rival both rule out a short confirmation")
            await adapter.cleanup()
        }
        print("PASS V4/V5 lagged first maturity, complete EOF, silence and prior brief overlapping rival")
    }

    private nonisolated static func v5TwoSourcesAndCancellation() async throws {
        let pair = [syntheticVoiceVector(referenceDistance: 0.10), syntheticVoiceVector(referenceDistance: 0.15)]
        let audio = OwnerReplayFixture(frames: 128_000).signal(0..<128_000)
        let scope = StreamingScopeFixture(embeddingsByCall: [1: pair, 2: pair])
        let runtime = MeetingParakeetNemotronRuntime(scope: scope)
        let config = MeetingFinalProcessingConfiguration(diarizationFingerprint: "synthetic-live-v5")
        try await runtime.withPreparedStreamingPCMTracks(trackIDs: [UUID(), UUID()], attemptID: UUID(),
            configuration: config, onProgress: { _, _ in }, body: { sessions in
                for session in sessions.values {
                    let live = try await session.recognize(window: .fixture(samples: audio, final: true), offset: 0, preview: nil)
                    try await session.recordWindowProcessing(.init(sourceStartSample: 0, sourceFrameCount: audio.count,
                        chargedPendingFrames: 0, maximumPendingFrames: 960_000))
                    let final = try await session.finishStreaming()
                    try require(live.confirmedLocalUserTokens == [] && final.confirmedLocalUserTokens == [],
                        "Two tracks cannot independently claim the same short owner")
                }
            })
        try require(scope.encoderCallCount == 2, "Both competing tracks must actually have eligible short audio")

        let held = StreamingScopeFixture(blockEncoderAtCall: 1, embeddingsByCall: [1: pair])
        let recorder = Recorder()
        let adapter = ownerAdapter(scope: held, recorder: recorder, diarizer: SyntheticDiarizer(Recorder()),
            policy: .streamingV4, preserveUnavailableEvidence: true, allowShortAtEOF: true)
        _ = try await recognizeOwnerRange(adapter, source: OwnerReplayFixture(frames: audio.count), range: 0..<audio.count)
        let finish = Task { try await adapter.finishStreaming() }
        for _ in 0..<5_000 {
            if !held.encodedClipFrameHistory.isEmpty { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        finish.cancel()
        held.releaseEncoder()
        do { _ = try await finish.value; throw FixtureFailure.invalid } catch is CancellationError {}
        await adapter.cleanup()
        try require(held.encodedClipFrameHistory.count == 1 && recorder.progress.allSatisfy { $0.confirmedLocalUserTokens == [] },
            "Cancelling final short evidence joins the one encoder without publishing a match")
        print("PASS V5 two-source short abstention and cancelled final encoder")
    }

    /// Exercise the extracted production scope, rather than passing a test-selected policy
    /// alone. The old V3 route must still confirm short live evidence under V2 scoring.
    private nonisolated static func v4ProductionScopeRoutingAndShortAbstention() async throws {
        for (fingerprint, frames, expectedFirst) in [
            ("synthetic-live", 128_000, Optional(112_000)),
            ("synthetic-live-v4", 112_000, nil),
            ("synthetic-live-v4", 128_000, nil),
            ("synthetic-live-v4", 160_000, nil),
            ("synthetic-live-v4", 320_000, Optional(176_000))
        ] {
            DebugLogger.shared.reset()
            let scope = StreamingScopeFixture(), recorder = Recorder()
            var configuration = MeetingFinalProcessingConfiguration()
            configuration.diarizationFingerprint = fingerprint
            let frozen = configuration
            let runtime = MeetingParakeetNemotronRuntime(scope: scope)
            let controller = MeetingStreamingPCMController.deferred { body in
                try await runtime.withPreparedStreamingPCM(trackID: UUID(), attemptID: UUID(), configuration: frozen,
                    onProgress: { recorder.observation($0) }, body: body)
            }
            let source = OwnerReplayFixture(frames: frames)
            let observed = try await controller.recognize(window: .fixture(samples: source.signal(0..<frames), final: true), offset: 0)
            let first = recorder.progress.first { $0.confirmedLocalUserTokens?.isEmpty == false }
            try require(first?.acceptedThroughSample == expectedFirst,
                "The production scope must select V4 full evidence while preserving V3's exact 7s decision")
            try require(!scope.snapshot.contains("asr-scope-closed") && !scope.snapshot.contains("speaker-scope-closed"),
                "Both live routes verify inside the prepared native scopes")
            if let first {
                try require(first.batch.segments.isEmpty && first.asrStableThroughSample == nil,
                    "Acoustic confirmation may precede text and cannot invent canonical words or ASR coverage")
                try require(first.confirmedLocalUserTokens?.allSatisfy { $0.label == "slot-0" && $0.analysisEpochID.ordinal == 0 } == true,
                    "Real verification must return the exact native global token, never a generated witness token")
            }
            let final = try await controller.finishStreaming()
            let decisions = ownerDecisionLines
            try require(!decisions.isEmpty, "Actual verifier diagnostics must observe every encoded decision")
            let expectedPolicy = fingerprint == "synthetic-live" ? "streamingV2" : "streamingV4"
            try require(decisions.allSatisfy { $0.contains("policy=" + expectedPolicy) },
                "The production scope must route each exact recipe to its frozen verifier policy")
            if expectedFirst == nil {
                try require(recorder.progress.allSatisfy { $0.confirmedLocalUserTokens?.isEmpty != false }
                    && observed.confirmedLocalUserTokens?.isEmpty != false && final.confirmedLocalUserTokens?.isEmpty != false,
                    "Every live, pre-ASR and EOF observation must abstain for fewer than 10 clean seconds")
                try require(decisions.allSatisfy { !$0.contains("outcome=confirmed") }
                    && decisions.last?.contains("outcome=insufficientEvidence") == true,
                    "Short real encoded clips must fail internally, not merely lose a later visible label")
                try require(scope.encodedClipFrameHistory.flatMap { $0 }.allSatisfy { $0.count == 2 && $0.allSatisfy { (48_000..<80_000).contains($0) } },
                    "Short-abstention fixtures must actually encode two admissible 3-to-5s clips")
            } else {
                try require(final.confirmedLocalUserTokens == first?.confirmedLocalUserTokens,
                    "Finish preserves the valid confirmation instead of clearing an unchanged owner")
            }
            try require(scope.snapshot.last == "asr-scope-closed", "Finish must join both native scopes")
        }
        print("PASS actual production V3/V4 policy route, short internal/token abstention and mature pre-ASR confirmation")
    }

    private nonisolated static func v4MatureCacheSurvivesSilenceAndUnchangedEOF() async throws {
        DebugLogger.shared.reset()
        let scope = StreamingScopeFixture(), recorder = Recorder()
        let trackID = UUID()
        let token = MeetingBackendSpeakerToken(analysisEpochID: .init(trackID: trackID, ordinal: 0), label: "slot-0")
        // Padded turn edges leave exactly 20s of clean speech, hence no fractional pending
        // clean tail remains to change evidence at EOF after the long native silence.
        let source = OwnerReplayFixture(frames: 960_000, ranges: [0..<325_120])
        let adapter = v4Adapter(scope: scope, recorder: recorder,
            diarizer: ScheduledOwnerDiarizer([.init(slotIndex: 0, start: 0, end: 20.32)]), trackID: trackID, silentASR: true)
        let first = try await recognizeOwnerRange(adapter, source: source, range: 0..<320_000)
        try require(first.confirmedLocalUserTokens == [token] && first.batch.segments.isEmpty,
            "Mature acoustic evidence can be retained even when the ASR has no text")
        _ = try await recognizeOwnerRange(adapter, source: source, range: 320_000..<640_000)
        let settledCalls = scope.encoderCallCount, settledDecisions = ownerDecisionLines.count
        _ = try await recognizeOwnerRange(adapter, source: source, range: 640_000..<960_000)
        try require(scope.encoderCallCount == settledCalls && ownerDecisionLines.count == settledDecisions,
            "Long silence with no novel admitted speech must not re-encode or clear mature cached evidence")
        let final = try await adapter.finishStreaming()
        try require(scope.encoderCallCount == settledCalls && ownerDecisionLines.count == settledDecisions,
            "An unchanged EOF must preserve cached confirmation without unconditional clear or repeated inference")
        try require(final.confirmedLocalUserTokens == [token] && final.acceptedThroughSample == 960_000
            && final.processedThroughSample == 960_000 && final.asrStableThroughSample == 960_000,
            "Silence and Stop preserve exact source coverage and the same epoch-scoped owner token")
        guard let firstOwner = recorder.progress.firstIndex(where: { $0.confirmedLocalUserTokens == [token] }) else {
            throw FixtureFailure.invalid
        }
        try require(recorder.progress.dropFirst(firstOwner).allSatisfy { $0.confirmedLocalUserTokens == [token] && $0.batch.segments.isEmpty },
            "Every no-text progress observation after maturity retains the valid owner without manufacturing words")
        try require(scope.encodedClipFrameHistory.flatMap { $0 }.contains([80_000, 80_000]),
            "Maturity must come from the actual five-second encoded excerpts")
        await adapter.cleanup()
        do { _ = try await adapter.finishStreaming(); throw FixtureFailure.invalid }
        catch MeetingIncrementalDiarizationError.closed {}
        print("PASS V4 real 5+5 evidence, no-text publication, bounded silence, unchanged EOF and cleanup")
    }

    private nonisolated static func v4CachedMetadataAndShortCompetitors() async throws {
        let rows = [MeetingNemotronSpeakerSegment(slotIndex: 0, start: 0, end: 12),
                    .init(slotIndex: 1, start: 13, end: 20.5)]
        let source = OwnerReplayFixture(frames: 392_000, ranges: [0..<192_000, 208_000..<328_000])
        for (distances, expectedOutcome) in [
            (["slot-0": Float(0), "slot-1": Float(1)], "confirmed"),
            (["slot-0": Float(0), "slot-1": Float(0.05)], "winnerMargin"),
            (["slot-0": Float(0.2), "slot-1": Float(0)], "insufficientEvidence")
        ] {
            DebugLogger.shared.reset()
            let scope = StreamingScopeFixture(distancesBySlot: distances), recorder = Recorder()
            let adapter = v4Adapter(scope: scope, recorder: recorder, diarizer: ScheduledOwnerDiarizer(rows))
            _ = try await recognizeOwnerRange(adapter, source: source, range: 0..<320_000)
            _ = try await recognizeOwnerRange(adapter, source: source, range: 320_000..<392_000)
            let cachedDecisions = ownerDecisionLines.filter { diagnosticInteger($0, field: "profileCount") == 2 }
            try require(!cachedDecisions.isEmpty && cachedDecisions.allSatisfy { $0.contains("outcome=" + expectedOutcome) },
                "A short rival must remain in actual cache scoring; an ineligible best query cannot fall back to a mature runner")
            for line in cachedDecisions {
                try require(line.contains("0:measured:") && line.contains(":frames=80000+80000:full=true")
                    && line.contains("excerptFramesByProfile=[0:80000+80000,1:"),
                    "Cached owner diagnostics must retain its own encoded clip lengths when only the rival re-encodes")
                try require(line.contains("1:measured:") && line.contains(":full=false"),
                    "The valid short rival must be measured with its own known insufficient clip lengths")
            }
            try require(scope.encodedClipFrameHistory.last?.count == 1
                && scope.encodedClipFrameHistory.last?.first?.allSatisfy { (48_000..<80_000).contains($0) } == true,
                "The newest live encoder batch must contain only the short rival, so cache metadata cannot come from that batch")
            let final = try await adapter.finishStreaming()
            try require((final.confirmedLocalUserTokens?.isEmpty == false) == (expectedOutcome == "confirmed"),
                "Final emitted owner tokens must agree with the actual verifier outcome")
            let lastOwnerChange = recorder.progress.last { $0.confirmedLocalUserTokens?.isEmpty == false }
            try require(lastOwnerChange != nil, "The mature first voice must be confirmed before a new short competitor is admitted")
            if expectedOutcome != "confirmed" {
                try require(recorder.progress.contains { $0.acceptedThroughSample >= 320_000 && $0.confirmedLocalUserTokens == [] },
                    "A blocking short rival must immediately revoke the previously confirmed token on progress")
            }
            await adapter.cleanup()
        }
        print("PASS V4 cached per-profile diagnostic frames, short-rival scoring, revocation and no fallback")
    }

    private nonisolated static func v4ReplacementRevocationAndBoundedCache() async throws {
        let replacements: [StreamingScopeFixture.Response] = [.missing, .duplicate, .invalid, .foreignToken, .differentVoice, .failure]
        for response in replacements {
            DebugLogger.shared.reset()
            let scope = StreamingScopeFixture(responses: [4: response, 5: response]), recorder = Recorder()
            let adapter = v4Adapter(scope: scope, recorder: recorder, diarizer: SyntheticDiarizer(Recorder()))
            let source = OwnerReplayFixture(frames: 384_000)
            let mature = try await recognizeOwnerRange(adapter, source: source, range: 0..<320_000)
            try require(mature.confirmedLocalUserTokens?.isEmpty == false,
                "Replacement fixtures must start with a genuinely mature cached confirmation")
            let replaced = try await recognizeOwnerRange(adapter, source: source, range: 320_000..<384_000)
            let final = try await adapter.finishStreaming()
            try require(replaced.confirmedLocalUserTokens == [] && final.confirmedLocalUserTokens == [],
                "Missing, duplicate, invalid, unrequested, changed or failed encoded results must revoke prior cached ownership")
            guard let revoked = recorder.progress.firstIndex(where: { $0.acceptedThroughSample > 320_000 && $0.confirmedLocalUserTokens == [] }) else {
                throw FixtureFailure.invalid
            }
            try require(recorder.progress.dropFirst(revoked).allSatisfy { $0.confirmedLocalUserTokens == [] },
                "A stale mature entry cannot survive replacement or reappear during silence/EOF")
            try require(recorder.progress.allSatisfy { $0.confirmedLocalUserTokens?.allSatisfy { $0.label == "slot-0" } != false },
                "Unrequested encoder tokens cannot enter the cache or emitted identity snapshots")
            await adapter.cleanup()
        }
        DebugLogger.shared.reset()
        let scope = StreamingScopeFixture(), recorder = Recorder()
        let rows = (0..<8).map { MeetingNemotronSpeakerSegment(slotIndex: $0, start: Double($0 * 12), end: Double(($0 + 1) * 12)) }
        let source = OwnerReplayFixture(frames: 96 * 16_000)
        let adapter = v4Adapter(scope: scope, recorder: recorder, diarizer: ScheduledOwnerDiarizer(rows))
        for start in stride(from: 0, to: source.totalSampleCount, by: 320_000) {
            _ = try await recognizeOwnerRange(adapter, source: source, range: start..<min(source.totalSampleCount, start + 320_000))
        }
        let final = try await adapter.finishStreaming()
        let counts = ownerDecisionLines.compactMap { diagnosticInteger($0, field: "profileCount") }
        try require(counts.max() == 8 && counts.allSatisfy { $0 <= 8 },
            "The production adapter's complete encoded cache remains bounded at eight native slots")
        try require(final.confirmedLocalUserTokens?.count == 1 && final.confirmedLocalUserTokens?.first?.label == "slot-0",
            "All eight valid competitors remain available without replacing the mature owner's token")
        await adapter.cleanup()
        print("PASS V4 atomic replacement/invalid/failure revocation and actual eight-slot cache bound")
    }

    private nonisolated static func v4JoinedCancellation() async throws {
        DebugLogger.shared.reset()
        let scope = StreamingScopeFixture(blockEncoder: true), recorder = Recorder()
        var configuration = MeetingFinalProcessingConfiguration()
        configuration.diarizationFingerprint = "synthetic-live-v4"
        let frozen = configuration
        let runtime = MeetingParakeetNemotronRuntime(scope: scope)
        let controller = MeetingStreamingPCMController.deferred { body in
            try await runtime.withPreparedStreamingPCM(trackID: UUID(), attemptID: UUID(), configuration: frozen,
                onProgress: { recorder.observation($0) }, body: body)
        }
        let source = OwnerReplayFixture(frames: 128_000)
        let operation = Task { try await controller.recognize(window: .fixture(samples: source.signal(0..<128_000), final: true), offset: 0) }
        for _ in 0..<5_000 {
            if scope.snapshot.contains("voice-encode") { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        try require(scope.snapshot.contains("voice-encode"), "V4 cancellation must reach the real adapter's encoder boundary")
        let joined = Task { await controller.cancelAndWait(); scope.event("cancel-joined") }
        for _ in 0..<20 { await Task.yield() }
        try require(!scope.snapshot.contains("cancel-joined"), "V4 cancellation must join noncooperative inference")
        scope.releaseEncoder()
        await joined.value
        do { _ = try await operation.value; throw FixtureFailure.invalid } catch is CancellationError {}
        try require(recorder.progress.allSatisfy { $0.confirmedLocalUserTokens?.isEmpty != false }
            && ownerDecisionLines.allSatisfy { !$0.contains("outcome=confirmed") },
            "Cancelled V4 inference cannot produce an internal confirmed decision or emitted token")
        try require(scope.snapshot.contains("speaker-scope-closed") && scope.snapshot.contains("asr-scope-closed"),
            "V4 cancellation joins both prepared owners before returning")
        print("PASS V4 cancelled short evidence joins native owners without internal or emitted confirmation")
    }

    private nonisolated static func v4IncompleteRivalBlocksUntilValidReplacement() async throws {
        for response: StreamingScopeFixture.Response in [.missing, .duplicate, .invalid, .foreignToken] {
            DebugLogger.shared.reset()
            let scope = StreamingScopeFixture(responses: [5: response], distancesBySlot: ["slot-1": 0.05])
            let recorder = Recorder()
            let rows = [MeetingNemotronSpeakerSegment(slotIndex: 0, start: 0, end: 12),
                .init(slotIndex: 1, start: 13, end: 22), .init(slotIndex: 0, start: 26, end: 46)]
            let source = OwnerReplayFixture(frames: 736_000, ranges: [0..<192_000, 208_000..<352_000, 416_000..<736_000])
            let adapter = ownerAdapter(scope: scope, recorder: recorder,
                diarizer: ScheduledOwnerDiarizer(rows), policy: .streamingV4)
            let ambiguous = try await recognizeOwnerRange(adapter, source: source, range: 0..<320_000)
            try require(scope.encoderCallCount == 4 && ambiguous.confirmedLocalUserTokens == [],
                "The live fixture must first score both competing voices and reject their ambiguity")
            let missing = try await recognizeOwnerRange(adapter, source: source, range: 320_000..<384_000)
            try require(scope.encoderCallCount == 5 && missing.confirmedLocalUserTokens == [],
                "Losing only the rival must not promote the cached mature candidate; encoderCalls=\(scope.encoderCallCount)")
            let decisions = ownerDecisionLines.count
            _ = try await recognizeOwnerRange(adapter, source: source, range: 384_000..<704_000)
            let continued = try await recognizeOwnerRange(adapter, source: source, range: 704_000..<736_000)
            let final = try await adapter.finishStreaming()
            try require(scope.encoderCallCount >= 6 && ownerDecisionLines.count == decisions
                && continued.confirmedLocalUserTokens == [] && final.confirmedLocalUserTokens == [],
                "Other slots' valid updates and unchanged EOF cannot erase a missing-rival blocker")
            await adapter.cleanup()
        }
        DebugLogger.shared.reset()
        let scope = StreamingScopeFixture(responses: [5: .missing, 6: .differentVoice], distancesBySlot: ["slot-1": 0.05])
        let recorder = Recorder()
        let source = OwnerReplayFixture(frames: 480_000, ranges: [0..<192_000, 208_000..<432_000])
        let adapter = ownerAdapter(scope: scope, recorder: recorder,
            diarizer: ScheduledOwnerDiarizer([.init(slotIndex: 0, start: 0, end: 12), .init(slotIndex: 1, start: 13, end: 27)]),
            policy: .streamingV4)
        _ = try await recognizeOwnerRange(adapter, source: source, range: 0..<320_000)
        let missing = try await recognizeOwnerRange(adapter, source: source, range: 320_000..<352_000)
        try require(missing.confirmedLocalUserTokens == [] && scope.encoderCallCount == 5,
            "Replacement recovery must start with a real missing rival and no owner")
        let replaced = try await recognizeOwnerRange(adapter, source: source, range: 352_000..<480_000)
        let final = try await adapter.finishStreaming()
        try require(scope.encoderCallCount >= 6 && replaced.confirmedLocalUserTokens?.isEmpty == false
            && final.confirmedLocalUserTokens == replaced.confirmedLocalUserTokens,
            "A valid, now-distinct replacement for the affected rival must restore complete genuine scoring")
        await adapter.cleanup()
        print("PASS V4 incomplete rival blocks later unrelated batches and EOF, then valid replacement restores scoring")
    }

    private nonisolated static func unavailableRefreshPreservesMeasuredOwner() async throws {
        for response: StreamingScopeFixture.Response in [.missing, .duplicate, .invalid, .foreignToken, .failure] {
            DebugLogger.shared.reset()
            let scope = StreamingScopeFixture(responses: [4: response]), recorder = Recorder()
            let source = OwnerReplayFixture(frames: 480_000)
            let adapter = ownerAdapter(scope: scope, recorder: recorder,
                diarizer: EOFDeferredOwnerDiarizer([.init(slotIndex: 0, start: 0, end: 30)], liveThrough: 320_000),
                policy: .streamingV4, preserveUnavailableEvidence: true)
            _ = try await recognizeOwnerRange(adapter, source: source, range: 0..<320_000)
            let live = try await recognizeOwnerRange(adapter, source: source, range: 320_000..<480_000)
            try require(live.confirmedLocalUserTokens?.count == 1 && scope.encoderCallCount == 3,
                "Continuity starts with a measured mature owner, not a presumed first speaker")
            let final = try await adapter.finishStreaming()
            try require(scope.encodedClipFrameHistory.count == 4 && final.confirmedLocalUserTokens == live.confirmedLocalUserTokens,
                "Unavailable EOF refresh is not contrary acoustic evidence and cannot erase mature proof")
            await adapter.cleanup()
        }
        for response: StreamingScopeFixture.Response in [.failure, .missing] {
            let scope = StreamingScopeFixture(responses: [4: response, 5: .differentVoice])
            let source = OwnerReplayFixture(frames: 640_000)
            let adapter = ownerAdapter(scope: scope, recorder: Recorder(), diarizer: SyntheticDiarizer(Recorder()),
                policy: .streamingV4, preserveUnavailableEvidence: true)
            let prior = try await recognizeOwnerRange(adapter, source: source, range: 0..<320_000)
            let unavailable = try await recognizeOwnerRange(adapter, source: source, range: 320_000..<480_000)
            let recovered = try await recognizeOwnerRange(adapter, source: source, range: 480_000..<640_000)
            let final = try await adapter.finishStreaming()
            try require(prior.confirmedLocalUserTokens?.count == 1
                && unavailable.confirmedLocalUserTokens == prior.confirmedLocalUserTokens
                && scope.encoderCallCount == 5 && recovered.confirmedLocalUserTokens == [] && final.confirmedLocalUserTokens == [],
                "A live unavailable refresh preserves proof, then the next due measured contradiction still runs and revokes")
            await adapter.cleanup()
        }
        print("PASS unavailable EOF refresh preserves previously measured owner proof")
    }

    private nonisolated static func inconclusiveMeasuredRefreshRetainsFullProof() async throws {
        func vector(_ angle: Float) -> [Float] {
            [cos(angle), sin(angle)] + [Float](repeating: 0, count: 254)
        }
        DebugLogger.shared.reset()
        let initial = [vector(1), vector(0.8)]
        let refresh = [vector(1), vector(-0.25)]
        let scope = StreamingScopeFixture(responses: [5: .differentVoice], embeddingsByCall: [3: initial, 4: refresh])
        let recorder = Recorder(), source = OwnerReplayFixture(frames: 640_000)
        let adapter = ownerAdapter(scope: scope, recorder: recorder, diarizer: SyntheticDiarizer(Recorder()),
            policy: .streamingV4, preserveUnavailableEvidence: true)
        let confirmed = try await recognizeOwnerRange(adapter, source: source, range: 0..<320_000)
        try require(confirmed.confirmedLocalUserTokens?.count == 1, "The exact V4 scorer must first confirm a mature coherent pair")
        let inconclusive = try await recognizeOwnerRange(adapter, source: source, range: 320_000..<480_000)
        try require(scope.encoderCallCount == 4 && inconclusive.confirmedLocalUserTokens == confirmed.confirmedLocalUserTokens,
            "Disagreement between owner-compatible query clips cannot erase an earlier coherent mature confirmation")
        let contrary = try await recognizeOwnerRange(adapter, source: source, range: 480_000..<640_000)
        let final = try await adapter.finishStreaming()
        try require(contrary.confirmedLocalUserTokens == [] && final.confirmedLocalUserTokens == [],
            "A complete new reference-distance contradiction must still revoke, including at Stop")
        await adapter.cleanup()
        let negativeScope = StreamingScopeFixture(embeddingsByCall: Dictionary(uniqueKeysWithValues: (1...5).map { ($0, refresh) }))
        let negative = ownerAdapter(scope: negativeScope, recorder: Recorder(), diarizer: SyntheticDiarizer(Recorder()),
            policy: .streamingV4, preserveUnavailableEvidence: true)
        _ = try await recognizeOwnerRange(negative, source: source, range: 0..<320_000)
        let neverConfirmed = try await recognizeOwnerRange(negative, source: source, range: 320_000..<640_000)
        let negativeFinal = try await negative.finishStreaming()
        try require(neverConfirmed.confirmedLocalUserTokens == [] && negativeFinal.confirmedLocalUserTokens == [],
            "An owner-compatible but incoherent pair can never establish initial confirmation")
        await negative.cleanup()
        print("PASS owner-compatible inconclusive refresh retains full proof; measured contradiction revokes")
    }

    private nonisolated static func continuityProductionRecipeAndMeasuredRival() async throws {
        for (fingerprint, preserves) in [("synthetic-live-combined", false), ("synthetic-live-continuity", true)] {
            let scope = StreamingScopeFixture(responses: [4: .missing]), recorder = Recorder()
            var configuration = MeetingFinalProcessingConfiguration()
            configuration.diarizationFingerprint = fingerprint
            let frozen = configuration, runtime = MeetingParakeetNemotronRuntime(scope: scope)
            let controller = MeetingStreamingPCMController.deferred { body in
                try await runtime.withPreparedStreamingPCM(trackID: UUID(), attemptID: UUID(), configuration: frozen,
                    onProgress: { recorder.observation($0) }, body: body)
            }
            let source = OwnerReplayFixture(frames: 480_000)
            let prior = try await controller.recognize(window: .fixture(samples: source.signal(0..<320_000), final: true), offset: 0)
            try await controller.recordWindowProcessing(.init(sourceStartSample: 0, sourceFrameCount: 320_000,
                chargedPendingFrames: 0, maximumPendingFrames: 960_000))
            let refreshed = try await controller.recognize(window: .fixture(samples: source.signal(320_000..<480_000), final: true), offset: 20)
            try await controller.recordWindowProcessing(.init(sourceStartSample: 320_000, sourceFrameCount: 160_000,
                chargedPendingFrames: 0, maximumPendingFrames: 960_000))
            let final = try await controller.finishStreaming()
            try require(prior.confirmedLocalUserTokens?.count == 1 && scope.encoderCallCount == 4
                && refreshed.confirmedLocalUserTokens?.count == (preserves ? 1 : 0)
                && final.confirmedLocalUserTokens == refreshed.confirmedLocalUserTokens,
                "The exact production leaf enables continuity only for the new recipe, with unchanged inference cadence")
        }
        DebugLogger.shared.reset()
        let scope = StreamingScopeFixture(responses: [5: .missing], distancesBySlot: ["slot-1": 0.05]), recorder = Recorder()
        let source = OwnerReplayFixture(frames: 736_000, ranges: [0..<192_000, 208_000..<352_000, 416_000..<736_000])
        let adapter = ownerAdapter(scope: scope, recorder: recorder,
            diarizer: ScheduledOwnerDiarizer([.init(slotIndex: 0, start: 0, end: 12),
                .init(slotIndex: 1, start: 13, end: 22), .init(slotIndex: 0, start: 26, end: 46)]),
            policy: .streamingV4, preserveUnavailableEvidence: true)
        _ = try await recognizeOwnerRange(adapter, source: source, range: 0..<320_000)
        _ = try await recognizeOwnerRange(adapter, source: source, range: 320_000..<640_000)
        let returned = try await recognizeOwnerRange(adapter, source: source, range: 640_000..<736_000)
        let final = try await adapter.finishStreaming()
        try require(recorder.progress.contains { $0.confirmedLocalUserTokens?.count == 1 }
            && returned.confirmedLocalUserTokens == [] && final.confirmedLocalUserTokens == [],
            "A measured close rival revokes confirmation; later missing rival evidence and returning speech cannot restore it")
        await adapter.cleanup()
        print("PASS exact continuity leaf, frozen old recipe, complete rival ranking and no stale re-promotion")
    }

    private static func multipleSourceScopeAndNativeAdmission() async throws {
        let sourceA = UUID(), sourceB = UUID()
        let scope = StreamingScopeFixture()
        let runtime = MeetingParakeetNemotronRuntime(scope: scope)
        var configuration = MeetingFinalProcessingConfiguration()
        configuration.diarizationFingerprint = "synthetic-legacy-anonymous"
        let frozen = configuration
        let progress = Recorder()
        try await runtime.withPreparedStreamingPCMTracks(trackIDs: [sourceA, sourceB], attemptID: UUID(),
            configuration: frozen, onProgress: { source, observation in
                try require(observation.activity.allSatisfy { $0.token.analysisEpochID.trackID == source },
                    "Source progress must retain its own acoustic epoch")
                progress.event(source.uuidString)
            }, body: { sessions in
                try require(sessions.count == 2, "The shared scope cannot drop a source")
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for (source, session) in sessions {
                        group.addTask {
                            let frames = source == sourceA ? 16 : 31
                            let batch = try await session.recognize(window: .fixture(samples: [Float](repeating: 0.1, count: frames), final: true), offset: 0, preview: nil)
                            try require(batch.acceptedThroughSample == frames,
                                "Independent source clocks cannot consume another source's samples")
                            try await session.recordWindowProcessing(.init(sourceStartSample: 0, sourceFrameCount: frames,
                                chargedPendingFrames: 0, maximumPendingFrames: 960_000))
                            let final = try await session.finishStreaming()
                            try require(final.isFinal && final.acceptedThroughSample == frames,
                                "Each source drains its own exact final tail")
                        }
                    }
                    try await group.waitForAll()
                }
            })
        try require(scope.snapshot == ["asr-scope-open", "speaker-scope-open", "speaker-scope-closed", "asr-scope-closed"],
            "Two sources must open and close one prepared ASR and one speaker-weight scope")
        try require(Set(progress.snapshot) == Set([sourceA.uuidString, sourceB.uuidString]),
            "Both source identities reach the same scoped progress operation")
        for tracks in [[], [sourceA, sourceA], [sourceA, sourceB, UUID()]] {
            do {
                try await runtime.withPreparedStreamingPCMTracks(trackIDs: tracks, attemptID: UUID(),
                    configuration: frozen, onProgress: { _, _ in }, body: { _ in throw FixtureFailure.invalid })
                throw FixtureFailure.invalid
            } catch MeetingPCMInputError.unsupportedRuntime {}
        }
        let native = NativeAdmissionProbe()
        let gate = MeetingStreamingInferenceGate()
        let asr = MeetingSerializedParakeetASRSession(session: native, gate: gate)
        async let a = asr.transcribeWithTimings([1])
        async let b = asr.transcribeWithTimings([2])
        _ = try await (a, b)
        let successful = await native.counts
        try require(successful.calls == 2 && successful.maximumActive == 1,
            "Different source calls must never overlap in the prepared native provider")
        do { _ = try await asr.transcribeWithTimings([-1]); throw FixtureFailure.invalid }
        catch FixtureFailure.inference {}
        _ = try await asr.transcribeWithTimings([3])
        await native.hold()
        let admitted = Task { try await asr.transcribeWithTimings([4]) }
        while await native.counts.calls < 5 { await Task.yield() }
        let cancelled = Task { try await asr.transcribeWithTimings([5]) }
        for _ in 0..<20 { await Task.yield() }
        cancelled.cancel()
        do { _ = try await cancelled.value; throw FixtureFailure.invalid } catch is CancellationError {}
        try require(await native.counts.calls == 5, "Cancelled queued inference must not enter native work")
        await native.release()
        _ = try await admitted.value
        _ = try await asr.transcribeWithTimings([6])
        let counts = await native.counts
        try require(counts.calls == 6 && counts.maximumActive == 1,
            "Failure and queued cancellation must return the native permit exactly once")
        print("PASS two-source production scope, independent clocks, bounded topology, serialized native ASR and queued cancellation")
    }

    private static func integerClockOwnsTranscriptOffsets() async throws {
        let recorder = Recorder(), runtime = make(recorder)
        _ = try await runtime.recognize(window: .fixture(samples: Array(repeating: 0.1, count: 292_800), final: true),
            offset: 0, preview: nil)
        try await runtime.recordWindowProcessing(.init(sourceStartSample: 0, sourceFrameCount: 292_800,
            chargedPendingFrames: 0, maximumPendingFrames: 960_000))
        let noisyOffset = 18.299999999999997
        let result = try await runtime.recognize(window: .fixture(samples: Array(repeating: 0.1, count: 67_200), final: true),
            offset: noisyOffset, preview: nil)
        try require(result.batch.segments.first?.start == Double(292_800) / 16_000,
            "The admitted integer source clock must own a word beginning at local zero")
        try await runtime.recordWindowProcessing(.init(sourceStartSample: 292_800, sourceFrameCount: 67_200,
            chargedPendingFrames: 0, maximumPendingFrames: 960_000))
        _ = try await runtime.finishStreaming()
        await runtime.cleanup()
        print("PASS integer source-clock offsets preserve words at fractional window starts")
    }

    /// The extracted production scope must choose the immutable leaf capability. A changed
    /// tail below its next live budget cannot force a new decision only because Stop occurs.
    private nonisolated static func ownerEOFCadenceProductionRoute() async throws {
        for (fingerprint, fullEvidence, preservesCadence) in [
            ("synthetic-live", false, false), ("synthetic-live-v4", true, false),
            ("synthetic-live-cadence", false, true), ("synthetic-live-combined", true, true)
        ] {
            DebugLogger.shared.reset()
            let scope = StreamingScopeFixture(responses: [4: .differentVoice]), recorder = Recorder()
            var configuration = MeetingFinalProcessingConfiguration()
            configuration.diarizationFingerprint = fingerprint
            let frozen = configuration, trackID = UUID()
            let token = MeetingBackendSpeakerToken(analysisEpochID: .init(trackID: trackID, ordinal: 0), label: "slot-0")
            let runtime = MeetingParakeetNemotronRuntime(scope: scope)
            let controller = MeetingStreamingPCMController.deferred { body in
                try await runtime.withPreparedStreamingPCM(trackID: trackID, attemptID: UUID(), configuration: frozen,
                    onProgress: { recorder.observation($0) }, body: body)
            }
            let source = OwnerReplayFixture(frames: 320_000)
            let live = try await controller.recognize(window: .fixture(samples: source.signal(0..<320_000), final: true), offset: 0)
            try require(live.confirmedLocalUserTokens == [token] && scope.encoderCallCount == 3,
                "Every recipe must verify the exact global owner token under its real scorer before Stop")
            let first = recorder.progress.first { $0.confirmedLocalUserTokens == [token] }
            try require(first?.acceptedThroughSample == (fullEvidence ? 176_000 : 112_000) && first?.batch.segments.isEmpty == true,
                "The new final cadence must preserve adaptive promotion before ASR and Stop")
            let history = scope.encodedClipFrameHistory, decisions = ownerDecisionLines.count
            let final = try await controller.finishStreaming()
            try require(scope.encoderCallCount == (preservesCadence ? 3 : 4),
                "Only recipes without final cadence may force an extra encode for the sub-cadence EOF tail")
            try require(final.confirmedLocalUserTokens == (preservesCadence ? [token] : []),
                "New EOF uses the exact last verified decision; old V3 keeps the final changed-voice rejection")
            try require(final.acceptedThroughSample == 320_000 && final.processedThroughSample == 320_000
                && final.asrStableThroughSample == 320_000,
                "Preserving cadence cannot discard final source or ASR coverage")
            try require(ownerDecisionLines.count == decisions + (preservesCadence ? 0 : 1)
                && (!preservesCadence || scope.encodedClipFrameHistory == history),
                "Skipped EOF cannot secretly replace cached profiles or recompute a different owner decision")
            try require(ownerDecisionLines.allSatisfy { $0.contains(fullEvidence ? "policy=streamingV4" : "policy=streamingV2") }
                && ownerDecisionLines.last?.contains(preservesCadence ? "outcome=confirmed" : "outcome=referenceDistance") == true,
                "The actual verifier retains its exact numerical policy and observes old final rejection")
            try require(scope.snapshot.last == "asr-scope-closed", "Both scopes must join after final publication")
        }
        // A real finite voice turn followed by long silence still has a fractional pending
        // quality tail. Its flush does not make repeated silence into novel clean speech.
        DebugLogger.shared.reset()
        let scope = StreamingScopeFixture(), recorder = Recorder(), trackID = UUID()
        let token = MeetingBackendSpeakerToken(analysisEpochID: .init(trackID: trackID, ordinal: 0), label: "slot-0")
        let source = OwnerReplayFixture(frames: 960_000, ranges: [0..<320_000])
        let adapter = ownerAdapter(scope: scope, recorder: recorder,
            diarizer: ScheduledOwnerDiarizer([.init(slotIndex: 0, start: 0, end: 20)]), trackID: trackID)
        _ = try await recognizeOwnerRange(adapter, source: source, range: 0..<320_000)
        _ = try await recognizeOwnerRange(adapter, source: source, range: 320_000..<640_000)
        let settled = scope.encoderCallCount
        _ = try await recognizeOwnerRange(adapter, source: source, range: 640_000..<960_000)
        let final = try await adapter.finishStreaming()
        try require(scope.encoderCallCount == settled && final.confirmedLocalUserTokens == [token]
            && final.asrStableThroughSample == 960_000,
            "Long silence, a fractional final quality flush and empty seal preserve the exact verified token without encoding")
        await adapter.cleanup()
        print("PASS actual old/new recipe routing, adaptive owner promotion, sub-cadence EOF and silence")
    }

    private nonisolated static func ownerEOFCadenceExactBoundaries() throws {
        let epoch = MeetingAnalysisEpochID(trackID: UUID(), ordinal: 0)
        func signal(_ frames: Int) -> [Float] { (0..<frames).map { 0.1 * sin(Float($0) * 0.031) } }
        func add(_ frames: Int, to collector: inout MeetingStreamingOwnerVoiceSamples) {
            collector.consumeCleanOwnerSamples(signal(frames)[...], slot: 0)
        }
        var collector = MeetingStreamingOwnerVoiceSamples(epoch: epoch, useAdaptiveOwnerEvidence: true)
        add(96_000, to: &collector)
        try require(collector.liveExcerpts(preserveCadenceAtEOF: true).map(\.clips).first?.map(\.count) == [48_000, 48_000],
            "First eligible live decision remains two independent three-second clips")
        let six = collector
        add(31_999, to: &collector)
        try require(collector.liveExcerpts(final: true, preserveCadenceAtEOF: true).isEmpty,
            "Flushing two seconds minus one clean frame cannot bypass the live retry budget")
        var exactEight = six
        add(32_000, to: &exactEight)
        try require(exactEight.liveExcerpts(final: true, preserveCadenceAtEOF: true).count == 1,
            "Exactly two new clean seconds must score at EOF")
        add(32_000, to: &exactEight)
        try require(exactEight.liveExcerpts(preserveCadenceAtEOF: true).count == 1,
            "The early two-second cadence remains active through ten clean seconds")
        var underTwenty = exactEight
        add(159_999, to: &underTwenty)
        try require(underTwenty.liveExcerpts(final: true, preserveCadenceAtEOF: true).isEmpty,
            "At maturity ten seconds minus one clean frame remains below the same live budget")
        add(160_000, to: &exactEight)
        try require(exactEight.liveExcerpts(final: true, preserveCadenceAtEOF: true).map(\.clips).first?.map(\.count) == [80_000, 80_000],
            "Exactly ten new clean seconds must score a mature pair at EOF")
        var oldV3 = six
        add(800, to: &oldV3)
        try require(oldV3.liveExcerpts(final: true).count == 1,
            "The exact old V3 default retains its forced final flush, even below two seconds")
        try require(exactEight.retainedVoiceFrames <= MeetingStreamingOwnerVoiceSamples.maximumAdaptiveVoiceFrames,
            "Cadence selection cannot expand the existing bounded evidence storage")
        print("PASS exact 2s/10s clean-frame boundaries, quality flush and old V3 compatibility")
    }

    private nonisolated static func ownerEOFFirstEligibility() async throws {
        for (frames, eligible) in [(100_800, false), (102_400, true)] {
            DebugLogger.shared.reset()
            let scope = StreamingScopeFixture(), recorder = Recorder(), trackID = UUID()
            let token = MeetingBackendSpeakerToken(analysisEpochID: .init(trackID: trackID, ordinal: 0), label: "slot-0")
            let source = OwnerReplayFixture(frames: frames)
            let adapter = ownerAdapter(scope: scope, recorder: recorder, diarizer: SyntheticDiarizer(Recorder()), trackID: trackID)
            let live = try await recognizeOwnerRange(adapter, source: source, range: 0..<frames)
            try require(live.confirmedLocalUserTokens == [] && scope.encoderCallCount == 0,
                "First eligibility fixture must reach Stop with no prior encoded owner candidate")
            let final = try await adapter.finishStreaming()
            try require(scope.encoderCallCount == (eligible ? 1 : 0)
                && final.confirmedLocalUserTokens == (eligible ? [token] : []),
                "Final collection must score the first genuinely eligible candidate and abstain below six clean seconds")
            try require(!eligible || ownerDecisionLines.last?.contains("outcome=confirmed") == true,
                "First EOF promotion must pass the actual verifier, not only emit a label")
            await adapter.cleanup()
        }
        print("PASS final quality collection, first eligible EOF verification and short abstention")
    }

    private nonisolated static func combinedOwnerEOFFirstEligibility() async throws {
        for (frames, evaluated) in [(100_800, false), (102_400, true)] {
            DebugLogger.shared.reset()
            let scope = StreamingScopeFixture(), recorder = Recorder()
            let source = OwnerReplayFixture(frames: frames)
            let adapter = ownerAdapter(scope: scope, recorder: recorder,
                diarizer: SyntheticDiarizer(Recorder()), policy: .streamingV4)
            let live = try await recognizeOwnerRange(adapter, source: source, range: 0..<frames)
            try require(live.confirmedLocalUserTokens == [] && scope.encoderCallCount == 0,
                "Short combined evidence has no premature live decision")
            let final = try await adapter.finishStreaming()
            try require(final.confirmedLocalUserTokens == [] && scope.encoderCallCount == (evaluated ? 1 : 0),
                "First eligibility at EOF must still satisfy full-clip evidence before promotion")
            try require(ownerDecisionLines.allSatisfy { $0.contains("policy=streamingV4") && $0.contains("outcome=insufficientEvidence") }
                && recorder.progress.allSatisfy { $0.confirmedLocalUserTokens?.isEmpty != false },
                "Every genuine short EOF evaluation and emitted observation abstains")
            await adapter.cleanup()
        }
        print("PASS combined full-evidence and EOF cadence short first-eligibility abstention")
    }

    private nonisolated static func ownerEOFDueEvidenceRevokes(policy: MeetingOwnerVoiceVerifier.Policy = .streamingV2) async throws {
        let responses: [StreamingScopeFixture.Response] = [.differentVoice, .missing, .duplicate, .invalid, .foreignToken, .failure]
        for response in responses {
            DebugLogger.shared.reset()
            let scope = StreamingScopeFixture(responses: [4: response]), recorder = Recorder()
            let source = OwnerReplayFixture(frames: 480_000)
            let adapter = ownerAdapter(scope: scope, recorder: recorder,
                diarizer: EOFDeferredOwnerDiarizer([.init(slotIndex: 0, start: 0, end: 30)], liveThrough: 320_000), policy: policy)
            _ = try await recognizeOwnerRange(adapter, source: source, range: 0..<320_000)
            let beforeStop = try await recognizeOwnerRange(adapter, source: source, range: 320_000..<480_000)
            try require(beforeStop.confirmedLocalUserTokens?.isEmpty == false && scope.encoderCallCount == 3,
                "A due EOF fixture must begin with a real confirmed owner and ten seconds of still-unscored PCM")
            let final = try await adapter.finishStreaming()
            try require(scope.encodedClipFrameHistory.count == 4 && final.confirmedLocalUserTokens == [],
                "A due changed, missing, duplicate, invalid, foreign or failed result must revoke the prior owner at EOF")
            let producesDecision: Bool
            switch response {
            case .failure: producesDecision = false
            case .differentVoice: producesDecision = true
            default: producesDecision = policy != .streamingV4
            }
            if !producesDecision {
                try require(ownerDecisionLines.count == 3, "Encoder failure cannot manufacture a verified final decision")
            } else {
                try require(ownerDecisionLines.count == 4 && ownerDecisionLines.last?.contains("outcome=confirmed") == false,
                    "Due replacement rejection must be produced by the actual verifier")
            }
            await adapter.cleanup()
        }
        DebugLogger.shared.reset()
        let scope = StreamingScopeFixture(distancesBySlot: ["slot-1": 0.05]), recorder = Recorder()
        let source = OwnerReplayFixture(frames: 480_000)
        let adapter = ownerAdapter(scope: scope, recorder: recorder,
            diarizer: EOFDeferredOwnerDiarizer([.init(slotIndex: 0, start: 0, end: 20),
                .init(slotIndex: 1, start: 20, end: 30)], liveThrough: 320_000), policy: policy)
        _ = try await recognizeOwnerRange(adapter, source: source, range: 0..<320_000)
        let prior = try await recognizeOwnerRange(adapter, source: source, range: 320_000..<480_000)
        try require(prior.confirmedLocalUserTokens?.isEmpty == false && scope.encoderCallCount == 3,
            "The new-rival fixture must have a confirmed owner before native EOF admission")
        let final = try await adapter.finishStreaming()
        try require(final.confirmedLocalUserTokens == [] && scope.encoderCallCount == 4
            && ownerDecisionLines.last?.contains("profileCount=2") == true
            && ownerDecisionLines.last?.contains("outcome=winnerMargin") == true,
            "A newly eligible EOF rival must compete with the cached owner and revoke an ambiguous confirmation")
        await adapter.cleanup()
        print("PASS due EOF conflict, missing/invalid/failure revocation and complete-cache rival ambiguity")
    }

    private nonisolated static func ownerEOFCancellationJoins(policy: MeetingOwnerVoiceVerifier.Policy = .streamingV2,
        preserveUnavailableEvidence: Bool = false) async throws {
        DebugLogger.shared.reset()
        let scope = StreamingScopeFixture(blockEncoderAtCall: 4), recorder = Recorder(), native = Recorder()
        let source = OwnerReplayFixture(frames: 480_000)
        let adapter = ownerAdapter(scope: scope, recorder: recorder,
            diarizer: EOFDeferredOwnerDiarizer([.init(slotIndex: 0, start: 0, end: 30)], liveThrough: 320_000, recorder: native),
            policy: policy, preserveUnavailableEvidence: preserveUnavailableEvidence)
        _ = try await recognizeOwnerRange(adapter, source: source, range: 0..<320_000)
        _ = try await recognizeOwnerRange(adapter, source: source, range: 320_000..<480_000)
        let decisions = ownerDecisionLines.count, observations = recorder.progress.count
        let finish = Task { try await adapter.finishStreaming() }
        for _ in 0..<5_000 {
            if scope.encodedClipFrameHistory.count == 4 { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        try require(scope.encodedClipFrameHistory.count == 4, "Cancellation must reach the due final encoder boundary")
        finish.cancel()
        let joined = Task { _ = try? await finish.value; await adapter.cleanup(); scope.event("cancel-joined") }
        for _ in 0..<20 { await Task.yield() }
        try require(!scope.snapshot.contains("cancel-joined") && !native.snapshot.contains("cleanup"),
            "Cancellation cannot retire the native session while noncooperative final encoding remains in flight")
        scope.releaseEncoder()
        await joined.value
        do { _ = try await finish.value; throw FixtureFailure.invalid } catch is CancellationError {}
        try require(ownerDecisionLines.count == decisions && recorder.progress.count == observations
            && native.snapshot == ["cleanup"],
            "Cancelled final evidence cannot produce a decision or observation, and cleanup must join once")
        print("PASS due final owner cancellation joins inference before native cleanup and publication")
    }

    private nonisolated static func liveOwnerBeforeStopAndJoinedCancellation() async throws {
        var configuration = MeetingFinalProcessingConfiguration()
        configuration.diarizationFingerprint = "synthetic-live"
        let frozen = configuration
        for failEncoder in [false, true] {
            let scope = StreamingScopeFixture(failEncoder: failEncoder)
            let runtime = MeetingParakeetNemotronRuntime(scope: scope)
            let recorder = Recorder()
            let controller = MeetingStreamingPCMController.deferred { body in
                try await runtime.withPreparedStreamingPCM(trackID: UUID(), attemptID: UUID(), configuration: frozen,
                    onProgress: { value in
                        recorder.observation(value)
                        if value.confirmedLocalUserTokens?.isEmpty == false { scope.event("live-owner") }
                    }, body: body)
            }
            let audio = (0..<320_000).map { 0.1 * sin(Float($0) * 0.031) }
            let observed = try await controller.recognize(window: .fixture(samples: audio, final: true), offset: 0)
            try require(!observed.isFinal && !scope.snapshot.contains("speaker-scope-closed"),
                "Live owner scoring must complete while capture and both prepared model scopes remain open")
            let first = recorder.progress.first { $0.confirmedLocalUserTokens?.isEmpty == false }
            try require((first != nil) == !failEncoder, "Unavailable encoding cannot manufacture a local user")
            if let first {
                try require(first.acceptedThroughSample == 112_000 && first.batch.segments.isEmpty,
                    "First synthetic owner evidence is ready at 7s, before ASR speaker publication and Stop")
            }
            let encodes = scope.snapshot.filter { $0 == "voice-encode" }.count
            try require(encodes == (failEncoder ? 1 : 3), "Novel evidence is scored at bounded 2s then 10s speech cadence")
            try await controller.recordWindowProcessing(.init(sourceStartSample: 0, sourceFrameCount: 320_000,
                chargedPendingFrames: 0, maximumPendingFrames: 384_000))
            _ = try await controller.recognize(window: .fixture(samples: [Float](repeating: 0, count: 320_000), final: true), offset: 20)
            let afterSettling = scope.snapshot.filter { $0 == "voice-encode" }.count
            try require(afterSettling <= encodes + (failEncoder ? 0 : 1),
                "Silence can settle the preceding speech horizon once, but cannot repeatedly rescore it")
            try await controller.recordWindowProcessing(.init(sourceStartSample: 320_000, sourceFrameCount: 320_000,
                chargedPendingFrames: 0, maximumPendingFrames: 384_000))
            _ = try await controller.recognize(window: .fixture(samples: [Float](repeating: 0, count: 320_000), final: true), offset: 40)
            try require(scope.snapshot.filter { $0 == "voice-encode" }.count == afterSettling,
                "Long silence cannot trigger repeated inference on unchanged evidence")
            _ = try await controller.finishStreaming()
            try require(scope.snapshot.last == "asr-scope-closed", "Finish joins all native owners after final evidence")
        }
        let scope = StreamingScopeFixture(blockEncoder: true)
        let runtime = MeetingParakeetNemotronRuntime(scope: scope)
        let controller = MeetingStreamingPCMController.deferred { body in
            try await runtime.withPreparedStreamingPCM(trackID: UUID(), attemptID: UUID(), configuration: frozen,
                onProgress: { value in
                    if value.confirmedLocalUserTokens?.isEmpty == false { scope.event("unexpected-owner") }
                }, body: body)
        }
        let audio = (0..<128_000).map { 0.1 * sin(Float($0) * 0.031) }
        let recognize = Task { try await controller.recognize(window: .fixture(samples: audio, final: true), offset: 0) }
        for _ in 0..<5_000 {
            if scope.snapshot.contains("voice-encode") { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        try require(scope.snapshot.contains("voice-encode"), "Live encoder must start before cancellation")
        let joined = Task { scope.event("cancel-called"); await controller.cancelAndWait(); scope.event("cancel-joined") }
        // On a busy machine twenty turns can pass before the cancelling task has even started.
        while !scope.snapshot.contains("cancel-called") { try await Task.sleep(nanoseconds: 1_000_000) }
        for _ in 0..<20 { await Task.yield() }
        try require(!scope.snapshot.contains("cancel-joined"), "Live cancellation must join noncooperative encoding")
        scope.releaseEncoder()
        await joined.value
        do { _ = try await recognize.value; throw FixtureFailure.invalid } catch is CancellationError {}
        try require(!scope.snapshot.contains("unexpected-owner"), "Cancelled live evidence cannot escape into publication")
        print("PASS V3 pre-Stop acoustic decision, bounded retries, silence, optional failure and joined live cancellation")
    }

    private static func invalidWindowCompletionFeedback() async throws {
        let recorder = Recorder(), runtime = make(recorder)
        _ = try await runtime.recognize(window: .fixture(samples: [0.1], final: true), offset: 0, preview: nil)
        let events = recorder.snapshot
        do {
            _ = try await runtime.recognize(window: .fixture(samples: [0.1], final: true), offset: 1.0 / 16_000, preview: nil)
            throw FixtureFailure.invalid
        } catch MeetingStreamingPCMControllerError.invalidScope {}
        try require(recorder.snapshot == events, "Missing publication receipt rejects the next window before native work")
        for value in [
            MeetingPCMWindowProcessingFeedback(sourceStartSample: 1, sourceFrameCount: 1, chargedPendingFrames: 0, maximumPendingFrames: 960_000),
            .init(sourceStartSample: 0, sourceFrameCount: 2, chargedPendingFrames: 0, maximumPendingFrames: 960_000),
            .init(sourceStartSample: 0, sourceFrameCount: 1, chargedPendingFrames: -1, maximumPendingFrames: 960_000),
            .init(sourceStartSample: 0, sourceFrameCount: 1, chargedPendingFrames: 960_001, maximumPendingFrames: 960_000)
        ] {
            do { try await runtime.recordWindowProcessing(value); throw FixtureFailure.invalid }
            catch MeetingStreamingPCMControllerError.invalidScope {}
        }
        let valid = MeetingPCMWindowProcessingFeedback(sourceStartSample: 0, sourceFrameCount: 1,
            chargedPendingFrames: 0, maximumPendingFrames: 960_000)
        try await runtime.recordWindowProcessing(valid)
        do { try await runtime.recordWindowProcessing(valid); throw FixtureFailure.invalid }
        catch MeetingStreamingPCMControllerError.invalidScope {}
        _ = try await runtime.recognize(window: .fixture(samples: [0.1], final: true), offset: 1.0 / 16_000, preview: nil)
        let final = try await runtime.finishStreaming()
        try require(final.acceptedThroughSample == 2 && final.asrStableThroughSample == 2,
                    "Invalid receipts cannot advance source coverage or prevent a corrected matching receipt")
        await runtime.cleanup()
        print("PASS missing, mismatched, duplicate and invalid-budget receipts without source mutation")
    }

    private static func completedWindowPacingFeedback() async throws {
        // Actual progressive ASR loop + prepared adapter + controller. Synthetic inference is
        // instantaneous; the delays stand for canonical privacy and the joined durable store.
        // Recording early is the prior bug, and must exhibit unnecessary optional work.
        func run(recordEarly: Bool = false, slowDownstream: Bool = false,
                 futurePCMWait: Bool = false, pending: Int = 0) async throws -> (calls: [String], text: [String]) {
            let recorder = Recorder(), prepared = make(recorder)
            // Judged over half a second, the delays below weigh as much as seconds of work do in a recording.
            prepared.pacing = MeetingPCMPreviewPacing(judgedAudioSeconds: 0.5)
            let controller = try await MeetingStreamingPCMController.prepare { body in
                do { try await body(prepared) } catch { await prepared.cleanup(); throw error }
                await prepared.cleanup()
            }
            let feedback = MeetingPCMWindowProcessingFeedback(sourceStartSample: 0, sourceFrameCount: 8_000,
                chargedPendingFrames: pending, maximumPendingFrames: 960_000)
            let first = MeetingPCMProgressiveWindow.fixture()
            let operation = Task { try await controller.recognize(window: first, offset: 0) }
            first.fixtureAppend(Array(repeating: 0.1, count: 4_000), final: false)
            try await self.waitUntil { recorder.snapshot.contains("asr:4000") }
            try require(recorder.snapshot.contains("asr:4000"), "First optional prefix must execute")
            if futurePCMWait { try await Task.sleep(for: .milliseconds(400)) }
            first.fixtureAppend(Array(repeating: 0.1, count: 4_000), final: true)
            let firstResult = try await operation.value
            if recordEarly { try await controller.recordWindowProcessing(feedback) }
            if slowDownstream {
                try await Task.sleep(for: .milliseconds(200)) // Canonical privacy.
                try await Task.sleep(for: .milliseconds(200)) // Persistence and projection.
            }
            if !recordEarly { try await controller.recordWindowProcessing(feedback) }
            let priorCalls = recorder.snapshot.filter { $0.hasPrefix("asr:") }.count
            let second = MeetingPCMProgressiveWindow.fixture()
            let secondOperation = Task { try await controller.recognize(window: second, offset: 0.5) }
            second.fixtureAppend(Array(repeating: 0.1, count: 4_000), final: false)
            try await self.waitUntil { recorder.snapshot.contains("progress:12000") }
            try require(recorder.snapshot.contains("progress:12000"),
                        "Suppressed prefixes still feed every sample to the diarizer and progress owner")
            // The progress callback precedes inference. Give its continuation time to run.
            try await Task.sleep(for: .milliseconds(10))
            second.fixtureAppend(Array(repeating: 0.1, count: 4_000), final: true)
            let secondResult = try await secondOperation.value
            try await controller.recordWindowProcessing(.init(sourceStartSample: 8_000, sourceFrameCount: 8_000,
                chargedPendingFrames: 0, maximumPendingFrames: 960_000))
            let final = try await controller.finishStreaming()
            try require(final.isFinal && final.asrStableThroughSample == 16_000,
                        "Pacing must preserve complete final source coverage")
            try require(recorder.snapshot.filter { $0.hasPrefix("dia:") } ==
                ["dia:0:4000", "dia:4000:4000", "dia:8000:4000", "dia:12000:4000"],
                "Pacing must preserve contiguous exactly-once speaker input")
            return (Array(recorder.snapshot.filter { $0.hasPrefix("asr:") }.dropFirst(priorCalls)),
                    [firstResult, secondResult].flatMap { $0.batch.segments.map { "\($0.text):\($0.start):\($0.end)" } })
        }
        let early = try await run(recordEarly: true, slowDownstream: true)
        let corrected = try await run(slowDownstream: true)
        let pressure = try await run(pending: 36 * 16_000)
        let waited = try await run(futurePCMWait: true)
        try require(early.calls == ["asr:4000", "asr:8000"], "Early timing misses mandatory downstream cost")
        try require(corrected.calls == ["asr:8000"], "Slow canonical privacy/store suppresses the next optional prefix")
        try require(pressure.calls == ["asr:8000"], "Charged 36 seconds suppresses optional work below the real 60-second ceiling")
        try require(waited.calls == early.calls, "Waiting for future captured PCM cannot suppress healthy previews")
        try require(corrected.text == early.text && pressure.text == early.text && waited.text == early.text,
                    "Optional work reduction cannot change final native text, timings or coverage")
        print("PASS post-publication pacing, charged pressure, unchanged canonical words and excluded future PCM waits")
    }

    private static func streamingPreviewDoesNotRepeatSealedPrivacy() async throws {
        for emptyFinal in [false, true] {
            let recorder = Recorder(), asr = LifecycleASR(recorder, decisions: [true])
            let runtime = MeetingPreparedStreamingRuntime(runtime: .init(), asr: asr,
                diarizer: SyntheticDiarizer(recorder), trackID: UUID(), attemptID: UUID(),
                configuration: .init(), speakerNameFormat: "Speaker %lld", onProgress: { _ in })
            let window = MeetingPCMProgressiveWindow.fixture()
            let operation = Task {
                try await runtime.recognize(window: window, offset: 0, preview: { batch in
                    try require(!batch.speechObservationIsFinal,
                        "The streaming adapter must not repeat final-window privacy as a preview")
                    recorder.event("preview-privacy:\(batch.segments.first?.end ?? -1)")
                })
            }
            for (index, frames) in [48_000, 160_000, 112_000].enumerated() {
                window.fixtureAppend(Array(repeating: Float(0.1), count: frames),
                                     final: index == 2 && !emptyFinal)
                try await self.waitUntil { recorder.snapshot.filter({ $0.hasPrefix("asr:") }).count >= index + 1 }
                try require(recorder.snapshot.filter { $0.hasPrefix("asr:") }.count >= index + 1,
                            "Each growing source update must still reach ASR")
                if index < 2 || emptyFinal {
                    try await self.waitUntil { recorder.snapshot.filter({ $0.hasPrefix("preview-privacy:") }).count >= index + 1 }
                    try require(recorder.snapshot.filter { $0.hasPrefix("preview-privacy:") }.count == index + 1,
                                "Genuinely growing observations retain the protected preview gate")
                }
            }
            if emptyFinal { window.fixtureAppend([], final: true) }
            let result = try await operation.value
            let expected = ["preview-privacy:3.0", "preview-privacy:13.0"]
                + (emptyFinal ? ["preview-privacy:20.0"] : [])
            try require(recorder.snapshot.filter { $0.hasPrefix("preview-privacy:") } == expected,
                "Only nonfinal growing observations may run preview privacy")
            try require(result.batch.segments.map(\.text) == ["synthetic"]
                && result.batch.segments.first?.end == 20
                && result.asrStableThroughSample == 320_000,
                "The complete native final text and timing still reach the canonical privacy owner")
            let final = try await runtime.finishStreaming()
            try require(final.isFinal && final.asrStableThroughSample == 320_000,
                        "Stop must flush the exact final source cursor without a preview")
            await runtime.cleanup()
        }
        print("PASS growing protected previews, no duplicate sealed privacy, final native words and Stop coverage")
    }

    private static func asyncNonSpeechAdmission() async throws {
        for quiet in [true, false] {
            let recorder = Recorder(), runtime = make(recorder)
            let window = MeetingPCMProgressiveWindow.fixture(samples: Array(repeating: 0, count: 48_000), final: true,
                confidentlyNonSpeech: { start, end in
                    recorder.event("query-begin")
                    try? await Task.sleep(for: .milliseconds(20))
                    recorder.event("query-end")
                    return quiet && start == 0 && end == 3
                })
            let result = try await runtime.recognize(window: window, offset: 0, preview: nil)
            try require(recorder.snapshot.contains("dia:0:48000") && recorder.snapshot.contains("query-end"),
                        "Every physical delta reaches diarization and the async query joins before inference")
            try require(recorder.snapshot.contains("asr:48000") == !quiet && result.batch.segments.isEmpty == quiet,
                        "Only a completed async negative proof skips ASR; uncertain evidence still recognizes")
            try require(result.acceptedThroughSample == 48_000 && result.asrStableThroughSample == 48_000,
                        "Measured non-speech preserves exact physical source coverage")
            _ = try await runtime.finishStreaming(); await runtime.cleanup()
        }
        let recorder = Recorder(), runtime = make(recorder)
        let window = MeetingPCMProgressiveWindow.fixture(samples: Array(repeating: 0, count: 48_000), final: true,
            confidentlyNonSpeech: { _, _ in
                recorder.event("query-begin")
                do { try await Task.sleep(for: .seconds(5)); return true }
                catch { return false }
            })
        let operation = Task { try await runtime.recognize(window: window, offset: 0, preview: nil) }
        try await self.waitUntil { recorder.snapshot.contains("query-begin") }
        try require(recorder.snapshot.contains("query-begin"), "Cancellation fixture reaches the actual async query seam")
        operation.cancel()
        do { _ = try await operation.value; throw FixtureFailure.invalid } catch is CancellationError {}
        try require(!recorder.snapshot.contains("asr:48000"), "Cancelled negative proof cannot start fallback ASR")
        await runtime.cleanup()

        let speechRecorder = Recorder(), speechRuntime = make(speechRecorder)
        let speechWindow = MeetingPCMProgressiveWindow.fixture(confidentlyNonSpeech: { _, _ in
            speechRecorder.event("activity-query")
            return speechRecorder.snapshot.contains("asr:48000")
        })
        let speechOperation = Task { try await speechRuntime.recognize(window: speechWindow, offset: 0, preview: nil) }
        speechWindow.fixtureAppend(Array(repeating: 0, count: 48_000), final: false)
        try await self.waitUntil { speechRecorder.snapshot.contains("asr:48000") }
        speechWindow.fixtureAppend(Array(repeating: 0, count: 48_000), final: true)
        let speechResult = try await speechOperation.value
        try require(speechRecorder.snapshot.filter { $0 == "activity-query" }.count == 1
                    && speechRecorder.snapshot.contains("asr:96000") && !speechResult.batch.segments.isEmpty,
                    "An accepted speech prefix never becomes a later negative-proof skip")
        _ = try await speechRuntime.finishStreaming(); await speechRuntime.cleanup()
        print("PASS async non-speech admission, exact coverage, cancellation before fallback ASR and accepted speech protection")
    }

    private static func lifecyclePreviewAdmission() async throws {
        // The production loop sees each boundary separately, including a no-PCM final seal.
        for (decisions, emptyFinal, expected) in [
            ([false], false, [320_000]),
            ([true], false, [48_000, 208_000, 320_000]),
            ([false, false, false, true], true, [320_000]),
            ([true, true, false, true], true, [48_000, 208_000, 320_000]),
            ([true], true, [48_000, 208_000, 320_000])
        ] {
            let recorder = Recorder(), asr = LifecycleASR(recorder, decisions: decisions)
            let window = MeetingPCMProgressiveWindow.fixture()
            let operation = Task {
                try await MeetingParakeetNemotronRuntime().recognizeProgressivePCMPhase(
                    session: asr, window: window, offset: 0,
                    epoch: .init(trackID: UUID(), ordinal: 0), attemptID: UUID(),
                    timing: .init(), permitsIntermediateObservations: true,
                    preview: { batch in recorder.event("preview:\(batch.segments.first?.end ?? -1)") },
                    consumePCM: { samples, start in
                        let expectedValue: Float = start == 0 ? 0.1 : start == 48_000 ? 0.2 : 0.3
                        try require(samples.allSatisfy { $0 == expectedValue }, "PCM deltas preserve distinct source values")
                        recorder.event("pcm:\(start):\(samples.count)")
                    })
            }
            for (index, delta) in [48_000, 160_000, 112_000].enumerated() {
                window.fixtureAppend(Array(repeating: Float(index + 1) / 10, count: delta),
                                     final: index == 2 && !emptyFinal)
                try await self.waitUntil { await asr.capabilityChecks >= index + 1 }
                try require(await asr.capabilityChecks >= index + 1, "Each PCM boundary must reach the dynamic capability")
            }
            if emptyFinal { window.fixtureAppend([], final: true) }
            let result = try await operation.value
            let calls = recorder.snapshot.filter { $0.hasPrefix("asr:") }
            try require(calls == expected.map { "asr:\($0)" }, "Optional prefixes and full-window final inference must follow lifecycle capability: \(calls)")
            let previews = recorder.snapshot.filter { $0.hasPrefix("preview:") }
            if decisions.first == true {
                try require(previews.prefix(2) == ["preview:3.0", "preview:13.0"],
                            "Foreground capability must retain growing-prefix observations")
            } else {
                try require(previews == ["preview:20.0"], "Suppressed prefixes publish only the canonical whole window")
            }
            try require(result.outputs.first?.sampleCount == 320_000 && result.boundedPCMSourceSampleCount == 320_000,
                        "A lifecycle transition cannot accept a stale 13-second prefix as the complete 20-second window")
            try require(recorder.snapshot.filter { $0.hasPrefix("pcm:") } ==
                ["pcm:0:48000", "pcm:48000:160000", "pcm:208000:112000"],
                "Every delta reaches the speaker consumer exactly once despite skipped preview inference")
        }

        let recorder = Recorder(), gate = StreamingScopeFixture(blockEncoder: true)
        let asr = LifecycleASR(recorder, decisions: [false], gate: gate)
        let operation = Task {
            defer { recorder.event("scope-closed") }
            return try await MeetingParakeetNemotronRuntime().recognizeProgressivePCMPhase(
                session: asr, window: .fixture(samples: [0.1], final: true), offset: 0,
                epoch: .init(trackID: UUID(), ordinal: 0), attemptID: UUID(),
                timing: .init(), permitsIntermediateObservations: true,
                preview: { _ in recorder.event("unexpected-preview") })
        }
        try await self.waitUntil { recorder.snapshot.contains("asr:1") }
        try require(recorder.snapshot.contains("asr:1"), "The noncooperative synthetic native inference must start")
        operation.cancel()
        for _ in 0..<20 { await Task.yield() }
        try require(!recorder.snapshot.contains("scope-closed"), "Cancellation cannot retire an in-flight ASR session")
        gate.releaseEncoder()
        do { _ = try await operation.value; throw FixtureFailure.invalid } catch is CancellationError {}
        try require(recorder.snapshot.contains("scope-closed") && !recorder.snapshot.contains("unexpected-preview"),
                    "Joined cancellation must prevent speculative publication")
        print("PASS lifecycle preview admission, exact PCM deltas, full-window final seals and joined native cancellation")
    }
    private nonisolated static func adaptiveOwnerEvidence() async throws {
        let epoch = MeetingAnalysisEpochID(trackID: UUID(), ordinal: 0)
        for frames in [95_999, 96_000, 101_119, 101_120, 128_000, 192_000, 320_000] {
            let source = OwnerReplayFixture(frames: frames)
            let activity = [MeetingNemotronSpeakerSegment(slotIndex: 0, start: 0, end: Double(frames) / 16_000)]
            var collector = MeetingStreamingOwnerVoiceSamples(epoch: epoch, useAdaptiveOwnerEvidence: true)
            for start in stride(from: 0, to: frames, by: 16_000) {
                let end = min(frames, start + 16_000)
                collector.append(source.signal(start..<end), sourceStartSample: start)
                collector.collect(activity: [.init(slotIndex: 0, start: 0, end: Double(end) / 16_000)], processedThroughSample: end)
                try require(collector.retainedPCMFrames <= MeetingStreamingOwnerVoiceSamples.maximumAdaptivePCMFrames, "V2 acoustic lookback is fixed")
                try require(collector.retainedVoiceFrames <= MeetingStreamingOwnerVoiceSamples.maximumAdaptiveVoiceFrames, "V2 per-slot evidence and pending quality blocks are bounded")
            }
            collector.collect(activity: activity, processedThroughSample: frames, final: true)
            let live = collector.takeExcerpts()
            let retained = try await MeetingSpeakerVoiceSamples.collectFirstAndLatest(epoch: epoch, source: source, segments: activity)
            try require(live.map(\.clips) == retained.map(\.clips), "Live and retained V2 select byte-identical bounded evidence")
            if frames < 101_120 { try require(live.isEmpty, "Fewer than six usable seconds cannot establish owner identity") }
            else {
                try require(live.count == 1 && live[0].clips.count == 2, "Six usable seconds provide two disjoint excerpts")
                try require(live[0].clips.allSatisfy { (48_000...80_000).contains($0.count) }, "V2 adapts clip length from3s through5s")
            }
            try require(source.requests.allSatisfy { $0.count <= 16_000 }, "Retained verification reads only bounded buffers")
        }
        let changed = OwnerReplayFixture(frames: 320_000, changesAt: 160_000)
        var reuse = MeetingStreamingOwnerVoiceSamples(epoch: epoch, useAdaptiveOwnerEvidence: true)
        for start in stride(from: 0, to: 320_000, by: 16_000) {
            reuse.append(changed.signal(start..<(start + 16_000)), sourceStartSample: start)
            reuse.collect(activity: [.init(slotIndex: 0, start: 0, end: Double(start + 16_000) / 16_000)], processedThroughSample: start + 16_000)
        }
        reuse.collect(activity: [.init(slotIndex: 0, start: 0, end: 20)], processedThroughSample: 320_000, final: true)
        let reuseClips = reuse.takeExcerpts()[0].clips
        try require(reuseClips[0].allSatisfy { $0 > 0 } && reuseClips[1].allSatisfy { $0 < 0 },
                    "Later voice evidence replaces the old second clip, exposing slot reuse to the identity verifier")

        let qualitySource = OwnerReplayFixture(frames: 30 * 16_000,
            clipped: [0..<6 * 16_000, 24 * 16_000..<30 * 16_000])
        var quality = MeetingStreamingOwnerVoiceSamples(epoch: epoch, useAdaptiveOwnerEvidence: true)
        for start in stride(from: 0, to: 30 * 16_000, by: 16_000) {
            quality.append(qualitySource.signal(start..<(start + 16_000)), sourceStartSample: start)
            quality.collect(activity: [.init(slotIndex: 0, start: 0, end: Double(start + 16_000) / 16_000)], processedThroughSample: start + 16_000)
        }
        quality.collect(activity: [.init(slotIndex: 0, start: 0, end: 30)], processedThroughSample: 480_000, final: true)
        let usable = quality.takeExcerpts()
        let restoredQuality = try await MeetingSpeakerVoiceSamples.collectFirstAndLatest(epoch: epoch, source: qualitySource,
            segments: [.init(slotIndex: 0, start: 0, end: 30)])
        try require(usable.count == 1 && usable[0].clips.flatMap { $0 }.allSatisfy { abs($0) < 0.99 },
                    "Clipped early/trailing native voice cannot poison usable first/latest evidence")
        try require(usable.map(\.clips) == restoredQuality.map(\.clips), "Retained V2 applies the same signal quality recovery")

        var overlap = MeetingStreamingOwnerVoiceSamples(epoch: epoch, useAdaptiveOwnerEvidence: true)
        for start in stride(from: 0, to: 12 * 16_000, by: 16_000) {
            var audio = changed.signal(start..<(start + 16_000))
            for index in audio.indices where (3 * 16_000..<5 * 16_000).contains(start + index) { audio[index] = 0.9 }
            overlap.append(audio, sourceStartSample: start)
            let through = Double(start + 16_000) / 16_000
            var intervals = [MeetingNemotronSpeakerSegment(slotIndex: 0, start: 0, end: through)]
            if through > 3 { intervals.append(.init(slotIndex: 1, start: 3, end: min(5, through))) }
            overlap.collect(activity: intervals, processedThroughSample: start + 16_000)
        }
        overlap.collect(activity: [.init(slotIndex: 0, start: 0, end: 12), .init(slotIndex: 1, start: 3, end: 5)],
            processedThroughSample: 192_000, final: true)
        let overlapSamples = overlap.takeExcerpts()
        try require(overlapSamples.count == 1 && overlapSamples[0].clips.flatMap { $0 }.allSatisfy { abs($0) < 0.5 },
                    "V2 excludes simultaneous voices and padded overlap edges before query admission")

        // Actual native interval admission with a second voice only190ms old at the
        // fast128 boundary. It is absent from the first snapshot, then backdates its start.
        let boundarySource = OwnerReplayFixture(frames: 192_000, overlaps: [160_800..<169_600])
        var native = MeetingFast32SpeakerIntervals(speakerCount: 8)
        func probabilities(_ frames: Range<Int>) -> [Float] {
            frames.flatMap { frame in (0..<8).map { slot -> Float in
                slot == 0 || (slot == 1 && (1_005..<1_060).contains(frame)) ? 0.9 : 0.1
            } }
        }
        var boundary = MeetingStreamingOwnerVoiceSamples(epoch: epoch, useAdaptiveOwnerEvidence: true)
        boundary.append(boundarySource.signal(0..<163_840), sourceStartSample: 0)
        try native.append(probabilities: probabilities(0..<1_024), frameCount: 1_024)
        let early = native.snapshot(duration: 10.24)
        try require(early.count == 1, "The actual native builder withholds the secondary voice until200ms")
        boundary.collect(activity: early, processedThroughSample: 163_840)
        boundary.append(boundarySource.signal(163_840..<192_000), sourceStartSample: 163_840)
        try native.append(probabilities: probabilities(1_024..<1_200), frameCount: 176)
        let finishedActivity = native.finish(duration: 12)
        boundary.collect(activity: finishedActivity, processedThroughSample: 192_000, final: true)
        let boundaryLive = boundary.takeExcerpts()
        let boundaryRetained = try await MeetingSpeakerVoiceSamples.collectFirstAndLatest(epoch: epoch,
            source: boundarySource, segments: finishedActivity)
        try require(boundaryLive.count == 1 && boundaryLive.map(\.clips) == boundaryRetained.map(\.clips),
                    "Late native admission cannot contaminate or change final live versus retained evidence")
        try require(boundaryLive[0].clips.flatMap { $0 }.allSatisfy { abs($0) < 0.5 },
                    "A secondary voice crossing the scoring boundary is excluded with its padded edges")

        // A no-text policy can acknowledge the complete acoustic cursor. The actual
        // adapter must retain owner-required activity even without transcript preroll.
        let admissionSession = MeetingPreparedStreamingRuntime(runtime: .init(), asr: SyntheticASR(Recorder()),
            diarizer: NativeBoundaryOwnerDiarizer(), trackID: epoch.trackID, attemptID: UUID(),
            configuration: .init(), speakerNameFormat: "Speaker %lld", collectOwnerEvidence: true,
            useAdaptiveOwnerEvidence: true, onProgress: { _ in })
        _ = try await admissionSession.recognize(window: .fixture(samples: boundarySource.signal(0..<176_000), final: true),
            offset: 0, preview: nil)
        try await admissionSession.discardActivity(beforeSample: 163_840)
        try await admissionSession.recordWindowProcessing(.init(sourceStartSample: 0, sourceFrameCount: 176_000,
            chargedPendingFrames: 0, maximumPendingFrames: 960_000))
        _ = try await admissionSession.recognize(window: .fixture(samples: boundarySource.signal(176_000..<192_000), final: true),
            offset: 11, preview: nil)
        _ = try await admissionSession.finishStreaming()
        let admissionLive = try admissionSession.ownerEvidence()?.samples ?? []
        try require(admissionLive.map(\.clips) == boundaryRetained.map(\.clips),
                    "Discard through the processed cursor cannot evict provisional owner activity or shift turn edges")
        await admissionSession.cleanup()

        for after in [0, 7] {
            let failedSource = OwnerReplayFixture(frames: 192_000, failAfterReads: after)
            let result = try await MeetingSpeakerVoiceSamples.collectFirstAndLatest(epoch: epoch, source: failedSource,
                segments: [.init(slotIndex: 0, start: 0, end: 12)])
            try require(result.isEmpty, "An optional owner reread failure discards all identity evidence without failing the transcript")
        }
        do {
            _ = try await MeetingSpeakerVoiceSamples.collectFirstAndLatest(epoch: epoch,
                source: OwnerReplayFixture(frames: 192_000, cancelRead: true),
                segments: [.init(slotIndex: 0, start: 0, end: 12)])
            throw FixtureFailure.invalid
        } catch is CancellationError {}

        var allSlots = MeetingStreamingOwnerVoiceSamples(epoch: epoch, useAdaptiveOwnerEvidence: true)
        let rows = (0..<8).map { MeetingNemotronSpeakerSegment(slotIndex: $0, start: Double($0 * 12), end: Double(($0 + 1) * 12)) }
        var maximumStored = 0
        for start in stride(from: 0, to: 96 * 16_000, by: 16_000) {
            allSlots.append(changed.signal(start..<(start + 16_000)), sourceStartSample: start)
            let through = Double(start + 16_000) / 16_000
            allSlots.collect(activity: rows.compactMap { row in
                let end = min(row.end, through)
                return end > row.start ? .init(slotIndex: row.slotIndex, start: row.start, end: end) : nil
            }, processedThroughSample: start + 16_000)
            maximumStored = max(maximumStored, allSlots.retainedVoiceFrames + allSlots.retainedPCMFrames)
        }
        let beforeSilence = allSlots.excerpts.map(\.clips)
        for second in 96..<(96 + 3_600) {
            let start = second * 16_000
            allSlots.append([Float](repeating: 0, count: 16_000), sourceStartSample: start)
            allSlots.collect(activity: [], processedThroughSample: start + 16_000)
            maximumStored = max(maximumStored, allSlots.retainedVoiceFrames + allSlots.retainedPCMFrames)
        }
        try require(allSlots.excerpts.map(\.clips) == beforeSilence && beforeSilence.count == 8,
                    "An hour of silence preserves all eight voices without replacing usable evidence")
        try require(maximumStored <= 1_600_000, "V2 retains at most6.4MB of sample elements across all eight slots")
        _ = allSlots.takeExcerpts()

        let lag = LaggedOwnerDiarizer()
        let session = MeetingPreparedStreamingRuntime(runtime: .init(), asr: SyntheticASR(Recorder()), diarizer: lag,
            trackID: epoch.trackID, attemptID: UUID(), configuration: .init(), speakerNameFormat: "Speaker %lld",
            collectOwnerEvidence: true, useAdaptiveOwnerEvidence: true, onProgress: { _ in })
        let source = OwnerReplayFixture(frames: 40 * 16_000, ranges: [12 * 16_000..<19 * 16_000])
        _ = try await session.recognize(window: .fixture(samples: source.signal(0..<320_000), final: true), offset: 0, preview: nil)
        try await session.recordWindowProcessing(.init(sourceStartSample: 0, sourceFrameCount: 320_000,
            chargedPendingFrames: 0, maximumPendingFrames: 960_000))
        _ = try await session.recognize(window: .fixture(samples: source.signal(320_000..<640_000), final: true), offset: 20, preview: nil)
        _ = try await session.finishStreaming()
        let live = try session.ownerEvidence()?.samples ?? []
        let retained = try await MeetingSpeakerVoiceSamples.collectFirstAndLatest(epoch: epoch, source: source,
            segments: [.init(slotIndex: 0, start: 12, end: 19)])
        try require(live.count == 1 && live.map(\.clips) == retained.map(\.clips),
                    "Twenty-second coalescing plus10.24s scoring lag cannot lose a later seven-second voice before silence")
        await session.cleanup()
        print("PASS V2 balanced first/latest evidence, retained/live parity, quality recovery, reuse and real acoustic lag")
    }

    private nonisolated static func ownerScopeRetiresModelsBeforeEncoder() async throws {
        for (failEncoder, legacyAnonymous, ownerV1) in [(false, false, false), (true, false, false), (false, true, false), (false, false, true)] {
            let scope = StreamingScopeFixture(failEncoder: failEncoder)
            var configuration = MeetingFinalProcessingConfiguration()
            if legacyAnonymous { configuration.diarizationFingerprint = "synthetic-legacy-anonymous" }
            if ownerV1 { configuration.diarizationFingerprint = "synthetic-owner-v1" }
            let frozenConfiguration = configuration
            let runtime = MeetingParakeetNemotronRuntime(scope: scope)
            let controller = MeetingStreamingPCMController.deferred { body in
                try await runtime.withPreparedStreamingPCM(trackID: UUID(), attemptID: UUID(), configuration: frozenConfiguration,
                    onProgress: { value in
                        if !value.batch.speakers.isEmpty {
                            try require(value.batch.segments.isEmpty, "Owner publication must never replace protected words")
                            try require(value.batch.speakers.allSatisfy(\.isLocalUser), "Only verified owner identities are promoted")
                            scope.event("identity-published")
                        }
                    }, body: body)
            }
            let audio = (0..<128_000).map { 0.1 * sin(Float($0) * 0.031) }
            _ = try await controller.recognize(window: .fixture(samples: audio, final: true), offset: 0)
            let finished = try await controller.finishStreaming()
            try require(finished.isFinal, "An unavailable optional encoder cannot fail completed anonymous speech")
            let events = scope.snapshot
            try require(events.prefix(4) == ["asr-scope-open", "speaker-scope-open", "speaker-scope-closed", "asr-scope-closed"],
                        "Both native inference scopes must retire before owner encoding")
            if legacyAnonymous {
                try require(events.count == 4, "A frozen anonymous recipe cannot run a new owner stage even when a profile exists")
            } else {
                try require(events.dropFirst(4).first == "voice-encode", "The voice encoder runs only after both model scopes close")
            }
            try require(events.contains("identity-published") == (!failEncoder && !legacyAnonymous),
                        "An unavailable encoder or legacy recipe preserves anonymous speech without claiming owner identity")
            if !legacyAnonymous {
                let expected = ownerV1 ? 48_000 : 61_440
                try require(scope.encodedClipFrames == [[expected, expected]],
                            "Exact ownerV1 keeps two3s clips while V2 uses balanced first/latest evidence")
            }
        }
        print("PASS actual production streaming scope releases both model owners before optional encoder and identity publication")
    }

    private static func adoptedPairRetiresModelsBeforeEncoder() async throws {
        let events = StreamingScopeFixture()
        let parked = MeetingRetainedDiarizationScope { body in
            events.event("idle-speaker-scope-open")
            defer { events.event("idle-speaker-scope-closed") }
            try await body(StreamingFactoryWitness())
        }
        try await parked.waitUntilReady()
        let configuration = MeetingFinalProcessingConfiguration()
        let pair = MeetingIdleParakeetNemotronResources(configuration: configuration, artifact: .init(),
            asr: MeetingASRPreparedProvider(), speakerScope: parked)
        try pair.adopt(configuration: configuration, artifact: .init())
        let runtime = MeetingParakeetNemotronRuntime(scope: events, idleResources: pair)
        let controller = MeetingStreamingPCMController.deferred { body in
            try await runtime.withPreparedStreamingPCM(trackID: UUID(), attemptID: UUID(), configuration: configuration,
                onProgress: { _ in }, body: body)
        }
        let audio = (0..<128_000).map { 0.1 * sin(Float($0) * 0.031) }
        _ = try await controller.recognize(window: .fixture(samples: audio, final: true), offset: 0)
        let final = try await controller.finishStreaming()
        let trace = events.snapshot
        try require(final.isFinal && trace.contains("asr-provider-adopted"), "The prepared pair reaches the actual streaming body")
        try require(!trace.contains("speaker-scope-open"), "An adopted factory must not enter another native load scope")
        try require(trace == ["idle-speaker-scope-open", "asr-provider-adopted", "asr-scope-open",
            "idle-speaker-scope-closed", "asr-scope-closed", "voice-encode"],
            "The adopted lexical scope and ASR scope both join before optional owner encoding")
        await pair.cleanup()
        try require(events.snapshot == trace, "Parent cleanup cannot repeat native release or inference")
        print("PASS actual production streaming scope adopts the retained pair without a second speaker load and joins both owners")
    }

    private static func optionalOwnerPreflightAndCancellation() async throws {
        let store = MeetingDiarizationModelStore.witness
        store.requests = []
        try await PichiMeetingProviderFactory.prepareSpeakerResources(for: .init())
        try require(store.requests == [[.speakerSeparation]],
                    "Missing optional owner resources cannot block an installed streaming speaker model")
        var offline = MeetingFinalProcessingConfiguration()
        offline.effectiveSpeakerProcessingMode = .afterRecording
        do { try await PichiMeetingProviderFactory.prepareSpeakerResources(for: offline); throw FixtureFailure.invalid }
        catch StreamingScopeFailure.encoder {}
        try require(store.requests.last == [.speakerSeparation, .voiceMatching],
                    "Existing offline resource preparation stays strict")

        let scope = StreamingScopeFixture(blockEncoder: true)
        let runtime = MeetingParakeetNemotronRuntime(scope: scope)
        let controller = MeetingStreamingPCMController.deferred { body in
            try await runtime.withPreparedStreamingPCM(trackID: UUID(), attemptID: UUID(), configuration: .init(),
                onProgress: { value in
                    if value.batch.speakers.contains(where: \.isLocalUser) { scope.event("unexpected-owner") }
                }, body: body)
        }
        let audio = (0..<128_000).map { 0.1 * sin(Float($0) * 0.031) }
        _ = try await controller.recognize(window: .fixture(samples: audio, final: true), offset: 0)
        let finish = Task { try await controller.finishStreaming() }
        try await self.waitUntil { scope.snapshot.contains("voice-encode") }
        try require(scope.snapshot.contains("voice-encode"), "The synthetic owner encoder must start")
        let joined = Task { await controller.cancelAndWait(); scope.event("cancel-joined") }
        for _ in 0..<20 { await Task.yield() }
        try require(!scope.snapshot.contains("cancel-joined"), "Cancellation must wait for noncooperative native encoding")
        scope.releaseEncoder()
        await joined.value
        do { _ = try await finish.value; throw FixtureFailure.invalid } catch is CancellationError {}
        try require(!scope.snapshot.contains("unexpected-owner"), "Cancelled evidence cannot publish a local-user identity")
        print("PASS optional streaming owner preflight and cancellation joins native encoding without false identity")
    }

    private nonisolated static func ownerEvidenceBoundsAndQuality() throws {
        let epoch = MeetingAnalysisEpochID(trackID: UUID(), ordinal: 0)
        func voice(_ count: Int, offset: Int = 0) -> [Float] {
            (0..<count).map { 0.1 * sin(Float($0 + offset) * 0.031) }
        }
        var short = MeetingStreamingOwnerVoiceSamples(epoch: epoch)
        short.append(voice(5 * 16_000), sourceStartSample: 0)
        short.collect(activity: [.init(slotIndex: 0, start: 0, end: 5)], processedThroughSample: 80_000)
        try require(short.excerpts.isEmpty, "Short evidence cannot force owner identification")

        var complete = MeetingStreamingOwnerVoiceSamples(epoch: epoch)
        complete.append(voice(8 * 16_000), sourceStartSample: 0)
        complete.collect(activity: [.init(slotIndex: 0, start: 0, end: 8)], processedThroughSample: 128_000)
        try require(complete.excerpts.count == 1 && complete.excerpts[0].clips.map(\.count) == [48_000, 48_000],
                    "Two independent three-second clips suffice for an existing global slot")
        try require(complete.excerpts[0].token.analysisEpochID == epoch, "Evidence retains the continuous epoch")
        let preserved = complete.excerpts[0].clips
        for ordinal in 0..<180 {
            let start = (8 + ordinal * 20) * 16_000
            complete.append([Float](repeating: 0, count: 320_000), sourceStartSample: start)
            complete.collect(activity: [], processedThroughSample: start + 320_000)
            try require(complete.retainedPCMFrames <= MeetingStreamingOwnerVoiceSamples.maximumPCMFrames,
                        "An hour of silence must not grow retained PCM")
            try require(complete.retainedVoiceFrames <= MeetingStreamingOwnerVoiceSamples.maximumVoiceFrames,
                        "Voice excerpt storage is bounded independently of meeting duration")
        }
        try require(complete.excerpts[0].clips == preserved, "Long silence does not overwrite accepted clean evidence")

        var overlap = MeetingStreamingOwnerVoiceSamples(epoch: epoch)
        var audio = voice(12 * 16_000)
        for index in (3 * 16_000)..<(5 * 16_000) { audio[index] = 0.9 }
        overlap.append(audio, sourceStartSample: 0)
        overlap.collect(activity: [.init(slotIndex: 0, start: 0, end: 12),
            .init(slotIndex: 1, start: 3, end: 5)], processedThroughSample: audio.count)
        try require(overlap.excerpts.count == 1 && overlap.excerpts[0].token.label == "slot-0",
                    "Only enough single-speaker evidence can establish a candidate")
        try require(overlap.excerpts[0].clips.flatMap { $0 }.allSatisfy { abs($0) < 0.5 },
                    "Overlapping samples and their padded edges never enter owner clips")

        for bad in [Float.zero, 1, Float.nan] {
            var silent = MeetingStreamingOwnerVoiceSamples(epoch: epoch)
            silent.append([Float](repeating: bad, count: 160_000), sourceStartSample: 0)
            silent.collect(activity: [.init(slotIndex: 0, start: 0, end: 10)], processedThroughSample: 160_000)
            try require(silent.excerpts.isEmpty, "Silence, clipped DC and invalid PCM cannot confirm the owner")
        }
        var incremental = MeetingStreamingOwnerVoiceSamples(epoch: epoch)
        let equivalent = voice(8 * 16_000)
        for start in stride(from: 0, to: equivalent.count, by: 1_600) {
            incremental.append(Array(equivalent[start..<(start + 1_600)]), sourceStartSample: start)
            incremental.collect(activity: [.init(slotIndex: 0, start: 0, end: Double(start + 1_600) / 16_000)],
                processedThroughSample: start + 1_600)
        }
        try require(incremental.excerpts.first?.clips == preserved,
                    "The same stable voice yields identical evidence with 100ms or bulk acoustic callbacks")
        var dense = MeetingStreamingOwnerVoiceSamples(epoch: epoch)
        dense.append(voice(160_000), sourceStartSample: 0)
        let overlapRows = (0..<8_192).map { index -> MeetingNemotronSpeakerSegment in
            .init(slotIndex: index % 8, start: Double(index / 8) / 128, end: min(10, Double(index / 8) / 128 + 2))
        }
        dense.collect(activity: overlapRows, processedThroughSample: 160_000)
        try require(dense.excerpts.isEmpty, "Dense simultaneous voices cannot manufacture clean owner clips")
        var delayed = MeetingStreamingOwnerVoiceSamples(epoch: epoch)
        delayed.append(voice(160_000), sourceStartSample: 0)
        delayed.collect(activity: [], processedThroughSample: 0)
        try require(delayed.excerpts.isEmpty, "Unscored audio is never treated as clean owner evidence")
        delayed.collect(activity: [.init(slotIndex: 0, start: 0, end: 10)], processedThroughSample: 160_000)
        try require(delayed.excerpts.count == 1, "A later scored watermark admits retained evidence")
        delayed.append([0.1], sourceStartSample: 180_000)
        try require(delayed.excerpts.isEmpty && delayed.retainedPCMFrames == 0,
                    "A discontinuity discards optional identity evidence rather than relabeling voices")
        print("PASS bounded streaming owner clips, short speech, long silence, overlap, quality and delayed scoring")
    }

}
