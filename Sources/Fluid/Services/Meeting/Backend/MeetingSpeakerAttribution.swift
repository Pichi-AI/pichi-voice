import CryptoKit
import Foundation

/// Presentation policy, frozen with the processing attempt. These are conservative product
/// choices, not calibrated probabilities or assumptions about a particular diarization model.
nonisolated struct MeetingSpeakerAttributionPolicy: Codable, Equatable, Sendable {
    // Version 2 preserves per-word residual suppression inside a validated interruption bout.
    // A previous attempt cannot replay changed ownership semantics under the same fingerprint.
    static let currentVersion = 2
    static let standard = Self(enableProvisionalSpeakerIdentities: true, enableStableSpeakerOpening: true,
                               enableCompleteReadingAssignment: true, enableIncomingGapReading: true,
                               enableTokenEmissionContext: true)
    /// Recognition without speaker labels assigns nobody: no identity of any kind is minted
    /// and no publication waits for attribution context.
    static let withoutSpeakers = Self(enableNeighborResolution: false, enableSameSpeakerPauseResolution: false,
                                      enableBriefInterruption: false, enableMainSpeakerContinuation: false,
                                      enableVoicedSpeakerAdmission: false)

    let schemaVersion: Int
    /// Arithmetic slack only. It never expands intervals or creates positive overlap.
    let comparisonTolerance: Double
    let maximumCandidateNoiseSeconds: Double
    let maximumCandidateNoiseActiveFraction: Double
    let minimumInterruptionSupportSeconds: Double
    let dominanceMinLeaderFraction: Double
    let dominanceMaxRunnerFraction: Double
    let dominanceMinRatio: Double
    let maximumUnknownRunSeconds: Double
    let maximumNeighborGapSeconds: Double
    let maximumBoundaryResidualSeconds: Double
    let maximumBriefInterruptionSeconds: Double
    let maximumInterruptionWordSeconds: Double
    let maximumBriefInterruptionGapSeconds: Double
    let enableDominance: Bool
    let enableNeighborResolution: Bool
    let enableSameSpeakerPauseResolution: Bool
    let enableBriefInterruption: Bool
    let enableMainSpeakerContinuation: Bool
    let enableIndependentAcousticAnchors: Bool
    /// A pure independently selected reply ends a pending mixed bout instead of being
    /// reassigned to the surrounding participant. Absent in frozen older attempts.
    let preserveIndependentSpeakerTurns: Bool
    /// Admit identities from real voiced bouts, including repeated brief replies in one
    /// attempt. Missing in older frozen attempts, whose word-envelope admission stays intact.
    let enableVoicedSpeakerAdmission: Bool
    /// Durable reading identities for speech whose acoustic identity is not yet qualified.
    /// Missing preserves the former unnamed-word behavior of frozen attempts.
    let enableProvisionalSpeakerIdentities: Bool
    /// Open additional product identities only after voiced qualification. Brief unresolved
    /// text can use bounded existing-speaker context without becoming acoustic evidence.
    /// Missing preserves the identity allocation of previously frozen attempts.
    let enableStableSpeakerOpening: Bool
    /// Every admitted speech fragment has a reading participant. Acoustic uncertainty remains
    /// in native evidence; this additive flag preserves replay of older frozen attempts.
    let enableCompleteReadingAssignment: Bool
    /// Tokenless words in a real pause before a different voice follow the incoming turn.
    /// Missing keeps the former complete-reading policy and its exact fingerprint.
    let enableIncomingGapReading: Bool
    /// Decoder emissions locate lexical evidence, not the acoustic extent of a spoken word.
    /// Join an unsupported opening emission to the next independently supported word from
    /// that same recognition invocation before publishing a participant turn.
    let enableTokenEmissionContext: Bool
    let maximumEmissionContextSeconds: Double

    init(
        schemaVersion: Int = Self.currentVersion,
        comparisonTolerance: Double = 0.000_000_001,
        maximumCandidateNoiseSeconds: Double = 0.08,
        maximumCandidateNoiseActiveFraction: Double = 0.2,
        minimumInterruptionSupportSeconds: Double = 0.08,
        dominanceMinLeaderFraction: Double = 0.5,
        dominanceMaxRunnerFraction: Double = 0.2,
        dominanceMinRatio: Double = 2,
        maximumUnknownRunSeconds: Double = 3.5,
        maximumNeighborGapSeconds: Double = 0.8,
        maximumBoundaryResidualSeconds: Double = 0.08,
        maximumBriefInterruptionSeconds: Double = 2,
        maximumInterruptionWordSeconds: Double = 3,
        maximumBriefInterruptionGapSeconds: Double = 0.08,
        enableDominance: Bool = true,
        enableNeighborResolution: Bool = true,
        enableSameSpeakerPauseResolution: Bool = true,
        enableBriefInterruption: Bool = true,
        enableMainSpeakerContinuation: Bool = true,
        enableIndependentAcousticAnchors: Bool = true,
        preserveIndependentSpeakerTurns: Bool = true,
        enableVoicedSpeakerAdmission: Bool = true,
        enableProvisionalSpeakerIdentities: Bool = false,
        enableStableSpeakerOpening: Bool = false,
        enableCompleteReadingAssignment: Bool = false,
        enableIncomingGapReading: Bool = false,
        enableTokenEmissionContext: Bool = false,
        maximumEmissionContextSeconds: Double = 2
    ) {
        self.schemaVersion = schemaVersion
        self.comparisonTolerance = comparisonTolerance
        self.maximumCandidateNoiseSeconds = maximumCandidateNoiseSeconds
        self.maximumCandidateNoiseActiveFraction = maximumCandidateNoiseActiveFraction
        self.minimumInterruptionSupportSeconds = minimumInterruptionSupportSeconds
        self.dominanceMinLeaderFraction = dominanceMinLeaderFraction
        self.dominanceMaxRunnerFraction = dominanceMaxRunnerFraction
        self.dominanceMinRatio = dominanceMinRatio
        self.maximumUnknownRunSeconds = maximumUnknownRunSeconds
        self.maximumNeighborGapSeconds = maximumNeighborGapSeconds
        self.maximumBoundaryResidualSeconds = maximumBoundaryResidualSeconds
        self.maximumBriefInterruptionSeconds = maximumBriefInterruptionSeconds
        self.maximumInterruptionWordSeconds = maximumInterruptionWordSeconds
        self.maximumBriefInterruptionGapSeconds = maximumBriefInterruptionGapSeconds
        self.enableDominance = enableDominance
        self.enableNeighborResolution = enableNeighborResolution
        self.enableSameSpeakerPauseResolution = enableSameSpeakerPauseResolution
        self.enableBriefInterruption = enableBriefInterruption
        self.enableMainSpeakerContinuation = enableMainSpeakerContinuation
        self.enableIndependentAcousticAnchors = enableIndependentAcousticAnchors
        self.preserveIndependentSpeakerTurns = preserveIndependentSpeakerTurns
        self.enableVoicedSpeakerAdmission = enableVoicedSpeakerAdmission
        self.enableProvisionalSpeakerIdentities = enableProvisionalSpeakerIdentities
        self.enableStableSpeakerOpening = enableStableSpeakerOpening
        self.enableCompleteReadingAssignment = enableCompleteReadingAssignment
        self.enableIncomingGapReading = enableIncomingGapReading
        self.enableTokenEmissionContext = enableTokenEmissionContext
        self.maximumEmissionContextSeconds = maximumEmissionContextSeconds
    }

    /// Every word of a recording asks for it, and writing it out each time took half of making its paragraphs.
    var fingerprint: String { self == .standard ? Self.standardFingerprint : self.writtenFingerprint }
    private static let standardFingerprint = Self.standard.writtenFingerprint

    /// Exact, length-framed values avoid locale, delimiter and rounding collisions. Zero has one
    /// representation, including decoded negative zero. Its digest keeps per-word metadata bounded;
    /// the complete immutable policy remains stored once with the attempt, not reconstructed from
    /// its digest. No model or personal identity enters it.
    private var writtenFingerprint: String {
        func bits(_ value: Double) -> String { String(value == 0 ? 0 : value.bitPattern, radix: 16) }
        var entries: [(key: String, value: String)] = [
            ("attributionVersion", String(self.schemaVersion)),
            ("comparisonTolerance", bits(self.comparisonTolerance)),
            ("candidateNoiseCap", bits(self.maximumCandidateNoiseSeconds)),
            ("candidateNoiseActiveFraction", bits(self.maximumCandidateNoiseActiveFraction)),
            ("interruptionMinimumSupport", bits(self.minimumInterruptionSupportSeconds)),
            ("leaderFraction", bits(self.dominanceMinLeaderFraction)),
            ("runnerFraction", bits(self.dominanceMaxRunnerFraction)),
            ("leaderRatio", bits(self.dominanceMinRatio)),
            ("unknownRun", bits(self.maximumUnknownRunSeconds)),
            ("neighborGap", bits(self.maximumNeighborGapSeconds)),
            ("boundaryResidual", bits(self.maximumBoundaryResidualSeconds)),
            ("briefInterruption", bits(self.maximumBriefInterruptionSeconds)),
            ("interruptionWord", bits(self.maximumInterruptionWordSeconds)),
            ("interruptionGap", bits(self.maximumBriefInterruptionGapSeconds)),
            ("dominanceEnabled", String(self.enableDominance)),
            ("neighborsEnabled", String(self.enableNeighborResolution)),
            ("interruptionEnabled", String(self.enableBriefInterruption)),
        ]
        // Missing or disabled retains the exact v2 identity of already serialized attempts.
        // New pause semantics get an additive framed entry without invalidating old decoders.
        if self.enableSameSpeakerPauseResolution {
            entries.append(("sameSpeakerPauseEnabled", "true"))
        }
        if self.enableMainSpeakerContinuation {
            entries.append(("mainSpeakerContinuationEnabled", "true"))
        }
        if self.enableIndependentAcousticAnchors {
            entries.append(("independentAcousticAnchorsEnabled", "true"))
        }
        if self.preserveIndependentSpeakerTurns {
            entries.append(("independentSpeakerTurnsPreserved", "true"))
        }
        if self.enableVoicedSpeakerAdmission {
            entries.append(("voicedSpeakerAdmissionEnabled", "true"))
        }
        if self.enableProvisionalSpeakerIdentities {
            entries.append(("provisionalSpeakerIdentitiesEnabled", "true"))
        }
        if self.enableStableSpeakerOpening {
            entries.append(("stableSpeakerOpeningEnabled", "true"))
        }
        if self.enableCompleteReadingAssignment {
            entries.append(("completeReadingAssignmentV1", "true"))
        }
        if self.enableIncomingGapReading {
            entries.append(("incomingGapReadingV1", "true"))
        }
        if self.enableTokenEmissionContext {
            entries.append(("tokenEmissionContextV1", "true"))
            entries.append(("emissionContextSeconds", bits(self.maximumEmissionContextSeconds)))
        }
        let canonical = MeetingConfigFingerprintEncoding.encode(entries)
        let digest = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        return "speaker-attribution-v\(self.schemaVersion):\(digest)"
    }

    func validated() throws -> Self {
        guard self.schemaVersion == Self.currentVersion else {
            throw MeetingSpeakerAttributionError.unsupportedPolicyVersion(self.schemaVersion)
        }
        let nonnegative = [self.maximumCandidateNoiseSeconds, self.minimumInterruptionSupportSeconds, self.maximumUnknownRunSeconds,
                           self.maximumNeighborGapSeconds, self.maximumBoundaryResidualSeconds,
                           self.maximumBriefInterruptionSeconds, self.maximumInterruptionWordSeconds,
                           self.maximumBriefInterruptionGapSeconds, self.maximumEmissionContextSeconds]
        guard self.comparisonTolerance.isFinite, (0...0.000_001).contains(self.comparisonTolerance),
              nonnegative.allSatisfy({ $0.isFinite && $0 >= 0 }),
              self.maximumCandidateNoiseActiveFraction.isFinite,
              (0...1).contains(self.maximumCandidateNoiseActiveFraction),
              self.dominanceMinLeaderFraction.isFinite,
              (0...1).contains(self.dominanceMinLeaderFraction),
              self.dominanceMaxRunnerFraction.isFinite,
              (0...1).contains(self.dominanceMaxRunnerFraction),
              self.dominanceMinRatio.isFinite, self.dominanceMinRatio >= 1
        else { throw MeetingSpeakerAttributionError.invalidPolicy }
        return self
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, comparisonTolerance, maximumCandidateNoiseSeconds, maximumCandidateNoiseActiveFraction
        case minimumInterruptionSupportSeconds, dominanceMinLeaderFraction
        case dominanceMaxRunnerFraction, dominanceMinRatio, maximumUnknownRunSeconds
        case maximumNeighborGapSeconds, maximumBoundaryResidualSeconds, maximumBriefInterruptionSeconds
        case maximumInterruptionWordSeconds, maximumBriefInterruptionGapSeconds
        case enableDominance, enableNeighborResolution, enableSameSpeakerPauseResolution, enableBriefInterruption
        case enableMainSpeakerContinuation
        case enableIndependentAcousticAnchors
        case preserveIndependentSpeakerTurns
        case enableVoicedSpeakerAdmission
        case enableProvisionalSpeakerIdentities
        case enableStableSpeakerOpening
        case enableCompleteReadingAssignment
        case enableIncomingGapReading
        case enableTokenEmissionContext, maximumEmissionContextSeconds
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            schemaVersion: c.decode(Int.self, forKey: .schemaVersion),
            comparisonTolerance: c.decode(Double.self, forKey: .comparisonTolerance),
            maximumCandidateNoiseSeconds: c.decode(Double.self, forKey: .maximumCandidateNoiseSeconds),
            maximumCandidateNoiseActiveFraction: c.decode(Double.self, forKey: .maximumCandidateNoiseActiveFraction),
            minimumInterruptionSupportSeconds: c.decode(Double.self, forKey: .minimumInterruptionSupportSeconds),
            dominanceMinLeaderFraction: c.decode(Double.self, forKey: .dominanceMinLeaderFraction),
            dominanceMaxRunnerFraction: c.decode(Double.self, forKey: .dominanceMaxRunnerFraction),
            dominanceMinRatio: c.decode(Double.self, forKey: .dominanceMinRatio),
            maximumUnknownRunSeconds: c.decode(Double.self, forKey: .maximumUnknownRunSeconds),
            maximumNeighborGapSeconds: c.decode(Double.self, forKey: .maximumNeighborGapSeconds),
            maximumBoundaryResidualSeconds: c.decode(Double.self, forKey: .maximumBoundaryResidualSeconds),
            maximumBriefInterruptionSeconds: c.decode(Double.self, forKey: .maximumBriefInterruptionSeconds),
            maximumInterruptionWordSeconds: c.decode(Double.self, forKey: .maximumInterruptionWordSeconds),
            maximumBriefInterruptionGapSeconds: c.decode(Double.self, forKey: .maximumBriefInterruptionGapSeconds),
            enableDominance: c.decode(Bool.self, forKey: .enableDominance),
            enableNeighborResolution: c.decode(Bool.self, forKey: .enableNeighborResolution),
            enableSameSpeakerPauseResolution: c.decodeIfPresent(Bool.self, forKey: .enableSameSpeakerPauseResolution) ?? false,
            enableBriefInterruption: c.decode(Bool.self, forKey: .enableBriefInterruption),
            enableMainSpeakerContinuation: c.decodeIfPresent(Bool.self, forKey: .enableMainSpeakerContinuation) ?? false,
            enableIndependentAcousticAnchors: c.decodeIfPresent(Bool.self, forKey: .enableIndependentAcousticAnchors) ?? false,
            preserveIndependentSpeakerTurns: c.decodeIfPresent(Bool.self, forKey: .preserveIndependentSpeakerTurns) ?? false,
            enableVoicedSpeakerAdmission: c.decodeIfPresent(Bool.self, forKey: .enableVoicedSpeakerAdmission) ?? false,
            enableProvisionalSpeakerIdentities: c.decodeIfPresent(Bool.self, forKey: .enableProvisionalSpeakerIdentities) ?? false,
            enableStableSpeakerOpening: c.decodeIfPresent(Bool.self, forKey: .enableStableSpeakerOpening) ?? false,
            enableCompleteReadingAssignment: c.decodeIfPresent(Bool.self, forKey: .enableCompleteReadingAssignment) ?? false,
            enableIncomingGapReading: c.decodeIfPresent(Bool.self, forKey: .enableIncomingGapReading) ?? false,
            enableTokenEmissionContext: c.decodeIfPresent(Bool.self, forKey: .enableTokenEmissionContext) ?? false,
            maximumEmissionContextSeconds: c.decodeIfPresent(Double.self, forKey: .maximumEmissionContextSeconds) ?? 2
        )
        _ = try self.validated()
    }
}

nonisolated struct MeetingSpeakerAttributionInterval: Codable, Equatable, Sendable {
    let start: Double
    let end: Double
    var duration: Double { self.end - self.start }
}

/// A proven discontinuity in the canonical analysis-time domain. It blocks contextual speaker
/// inference across missing or inadmissible evidence without inventing a text unit or identity.
nonisolated struct MeetingSpeakerAttributionContextBarrier: Codable, Equatable, Sendable {
    let analysisEpochID: MeetingAnalysisEpochID
    let interval: MeetingSpeakerAttributionInterval
}

nonisolated struct MeetingSpeakerAttributionCandidateSupport: Codable, Equatable, Sendable {
    let token: MeetingBackendSpeakerToken
    /// Positive half-open support, clipped to the original text envelope, unioned per token.
    let intervals: [MeetingSpeakerAttributionInterval]
    let supportSeconds: Double
    /// Suppression affects the presentation choice, never the retained acoustic evidence.
    let isSuppressed: Bool
}

nonisolated struct MeetingSpeakerAttributionIntersection: Codable, Equatable, Sendable {
    let tokens: [MeetingBackendSpeakerToken]
    let interval: MeetingSpeakerAttributionInterval
}

nonisolated enum MeetingSpeakerAttributionRelation: String, Codable, Sendable {
    case none, single, simultaneous, consecutive, conflict
}

nonisolated enum MeetingSpeakerAttributionRule: String, Codable, Sendable {
    case rawOnly, rawAssigned, singleAcousticSupport, residualSuppression, acousticDominance, insufficientSupport
    case ambiguous, conflict, barrier, neighborAgreement, incomingSpeaker, boundaryContinuation
    case briefInterruption, mainSpeakerContinuation, existingParticipantContext
    case foregroundDominance, readingParticipantContext

    /// These choices use only the current word's acoustic activity, before contextual passes.
    /// Heuristic uncertainty and independence from neighboring text are separate properties.
    var isIndependentAcousticSelection: Bool {
        switch self {
        case .singleAcousticSupport, .residualSuppression, .acousticDominance: return true
        default: return false
        }
    }

    var isHeuristic: Bool {
        switch self {
        case .neighborAgreement, .incomingSpeaker, .boundaryContinuation, .briefInterruption, .mainSpeakerContinuation, .existingParticipantContext,
             .residualSuppression, .acousticDominance, .foregroundDominance, .readingParticipantContext: return true
        default: return false
        }
    }
}

/// A presentation decision is distinct from the immutable native assignment. A chosen foreground
/// speaker owns a mixed ASR word for display only; this does not separate or re-recognize its text.
nonisolated struct MeetingSpeakerAttributionDecision: Codable, Equatable, Sendable {
    let unitID: String
    let rawAssignment: MeetingBackendSpeakerAssignment
    let candidates: [MeetingSpeakerAttributionCandidateSupport]
    let activeSupportSeconds: Double
    let simultaneousIntervals: [MeetingSpeakerAttributionIntersection]
    let relation: MeetingSpeakerAttributionRelation
    let selectedToken: MeetingBackendSpeakerToken?
    let rule: MeetingSpeakerAttributionRule
    let cueUnitIDs: [String]
    let backgroundTokens: [MeetingBackendSpeakerToken]
    let policyVersion: Int
    let policyFingerprint: String

    fileprivate func choosing(
        _ token: MeetingBackendSpeakerToken?, rule: MeetingSpeakerAttributionRule,
        cues: [String] = [], background: [MeetingBackendSpeakerToken] = []
    ) -> Self {
        Self(unitID: self.unitID, rawAssignment: self.rawAssignment, candidates: self.candidates,
             activeSupportSeconds: self.activeSupportSeconds, simultaneousIntervals: self.simultaneousIntervals,
             relation: self.relation, selectedToken: token, rule: rule, cueUnitIDs: cues,
             backgroundTokens: background, policyVersion: self.policyVersion, policyFingerprint: self.policyFingerprint)
    }
}

nonisolated enum MeetingSpeakerAttributionError: Error, Equatable {
    case unsupportedPolicyVersion(Int)
    case invalidPolicy
    case duplicateUnitID(String)
    case invalidUnit(String)
    case invalidTokenScope(String)
    case invalidActivity(Int)
    case preassignedAcousticUnit(String)
    case unknownBarrierUnit(String)
    case invalidBarrierEpoch
    case invalidContextBarrier(Int)
}

nonisolated struct MeetingSpeakerAttributionDiagnostics: Codable, Equatable, Sendable {
    var intervalQueryCount = 0
    var visitedIntervalNodeCount = 0
    var returnedIntervalCount = 0
    var normalizedIntervalCount = 0
}

nonisolated struct MeetingSpeakerAttributionResolution: Codable, Equatable, Sendable {
    let decisions: [MeetingSpeakerAttributionDecision]
    let diagnostics: MeetingSpeakerAttributionDiagnostics
}

/// Model-independent, deterministic postprocessing over admitted canonical evidence. Capture
/// admission, missing-audio barriers and identity links remain with their existing owners.
nonisolated enum MeetingSpeakerAttribution {
    private typealias Interval = MeetingSpeakerAttributionInterval
    private typealias Token = MeetingBackendSpeakerToken
    private typealias Decision = MeetingSpeakerAttributionDecision
    /// Cancellation cadence is a resource bound, not an acoustic or presentation threshold.
    private static let cancellationStride = 1024

    private static func checkCancellation(at position: Int) throws {
        if position % self.cancellationStride == 0 { try Task.checkCancellation() }
    }

    private static func sorted<T>(_ values: [T], by less: (T, T) -> Bool) throws -> [T] {
        try Task.checkCancellation()
        var comparisons = 0
        let result = try values.sorted { lhs, rhs in
            try self.checkCancellation(at: comparisons)
            comparisons += 1
            return less(lhs, rhs)
        }
        try Task.checkCancellation()
        return result
    }

    /// Initial native token projection for adapters with real word or utterance timing. Uses
    /// the same indexed acoustic engine in one batch and disables every contextual rule. The
    /// caller supplies unassigned units explicitly, so existing source assignments cannot be
    /// overwritten accidentally or become anchors during initial acoustic classification.
    static func acousticAssignments(
        units: [MeetingFinalTextUnit], activity: [MeetingBackendSpeakerActivity],
        policy: MeetingSpeakerAttributionPolicy = .standard
    ) throws -> [String: MeetingBackendSpeakerAssignment] {
        var epochs = Set<MeetingAnalysisEpochID>()
        for (position, unit) in units.enumerated() {
            try self.checkCancellation(at: position)
            guard case .unassigned = unit.speaker else {
                throw MeetingSpeakerAttributionError.preassignedAcousticUnit(unit.id)
            }
            epochs.insert(unit.analysisEpochID)
        }
        let resolution = try self.resolveWithDiagnostics(
            units: units, activity: activity, policy: policy, contextualBarrierEpochIDs: epochs
        )
        var assignments: [String: MeetingBackendSpeakerAssignment] = [:]
        assignments.reserveCapacity(units.count)
        for (position, decision) in resolution.decisions.enumerated() {
            try self.checkCancellation(at: position)
            if let selected = decision.selectedToken, decision.rule != .foregroundDominance {
                assignments[decision.unitID] = .assigned(selected)
            }
            else {
                // An indivisible utterance with two actual voices remains ambiguous even when
                // the shorter source would be suppressed for word-level presentation.
                let positive = decision.candidates.filter { $0.supportSeconds > policy.comparisonTolerance }.map(\.token)
                assignments[decision.unitID] = positive.count > 1 ? .ambiguous(positive) : .unassigned
            }
        }
        try Task.checkCancellation()
        return assignments
    }

    static func resolve(
        units: [MeetingFinalTextUnit], activity: [MeetingBackendSpeakerActivity],
        policy: MeetingSpeakerAttributionPolicy = .standard, barrierUnitIDs: Set<String> = [],
        contextualBarrierEpochIDs: Set<MeetingAnalysisEpochID> = [],
        contextualBarriers: [MeetingSpeakerAttributionContextBarrier] = []
    ) throws -> [MeetingSpeakerAttributionDecision] {
        try self.resolveWithDiagnostics(units: units, activity: activity, policy: policy,
                                        barrierUnitIDs: barrierUnitIDs,
                                        contextualBarrierEpochIDs: contextualBarrierEpochIDs,
                                        contextualBarriers: contextualBarriers).decisions
    }

    static func resolveWithDiagnostics(
        units: [MeetingFinalTextUnit], activity: [MeetingBackendSpeakerActivity],
        policy: MeetingSpeakerAttributionPolicy = .standard, barrierUnitIDs: Set<String> = [],
        contextualBarrierEpochIDs: Set<MeetingAnalysisEpochID> = [],
        contextualBarriers: [MeetingSpeakerAttributionContextBarrier] = []
    ) throws -> MeetingSpeakerAttributionResolution {
        _ = try policy.validated()
        try self.validate(units: units, activity: activity, barriers: barrierUnitIDs,
                          epochBarriers: contextualBarrierEpochIDs, contextualBarriers: contextualBarriers)
        try Task.checkCancellation()
        var diagnostics = MeetingSpeakerAttributionDiagnostics()
        let indexes = try self.makeIndexes(activity: activity, diagnostics: &diagnostics)
        let contextIndexes = try self.makeContextBarrierIndexes(contextualBarriers)
        let fingerprint = policy.fingerprint
        var partitions: [MeetingAnalysisEpochID: [MeetingFinalTextUnit]] = [:]
        for (position, unit) in units.enumerated() {
            try self.checkCancellation(at: position)
            partitions[unit.analysisEpochID, default: []].append(unit)
        }
        let orderedEpochs = try self.sorted(Array(partitions.keys), by: self.epochBefore)
        var output: [Decision] = []
        output.reserveCapacity(units.count)
        for epoch in orderedEpochs {
            try Task.checkCancellation()
            let ordered = try self.sorted(partitions[epoch]!, by: self.unitBefore)
            let index = try indexes[epoch] ?? ActivityIndex(entries: [])
            var decisions: [Decision] = []
            decisions.reserveCapacity(ordered.count)
            for unit in ordered {
                try Task.checkCancellation()
                let entries = try index.query(start: unit.analysisStart, end: unit.analysisEnd, diagnostics: &diagnostics)
                decisions.append(try self.acousticDecision(unit: unit, entries: entries, hasActivity: !index.entries.isEmpty,
                                                       policy: policy, fingerprint: fingerprint, barrier: barrierUnitIDs.contains(unit.id)))
            }
            if !contextualBarrierEpochIDs.contains(epoch) {
                let temporalBarriers = try self.overlappingUnits(ordered, tolerance: policy.comparisonTolerance)
                let anchors = zip(ordered, decisions).map { unit, decision in
                    self.isOriginalAnchor(unit: unit, decision: decision, policy: policy)
                        && !temporalBarriers.contains(unit.id) && !barrierUnitIDs.contains(unit.id)
                }
                if policy.enableTokenEmissionContext {
                    try self.resolveEmissionOnsets(units: ordered, decisions: &decisions, anchors: anchors,
                        temporalBarriers: temporalBarriers.union(barrierUnitIDs),
                        contextBarriers: contextIndexes[epoch], index: index,
                        policy: policy, diagnostics: &diagnostics)
                }
                if policy.enableNeighborResolution {
                    try self.resolveNeighbors(units: ordered, decisions: &decisions, anchors: anchors,
                                          temporalBarriers: temporalBarriers, contextBarriers: contextIndexes[epoch], policy: policy)
                }
                if policy.enableBriefInterruption {
                    try self.resolveInterruptions(
                        units: ordered, decisions: &decisions, anchors: anchors,
                        temporalBarriers: temporalBarriers, contextBarriers: contextIndexes[epoch], index: index, policy: policy,
                        diagnostics: &diagnostics
                    )
                }
                if policy.enableMainSpeakerContinuation {
                    try self.resolveMainSpeakerContinuation(
                        units: ordered, decisions: &decisions, anchors: anchors,
                        temporalBarriers: temporalBarriers, contextBarriers: contextIndexes[epoch],
                        policy: policy
                    )
                }
            }
            if policy.enableCompleteReadingAssignment, !contextualBarrierEpochIDs.contains(epoch), contextIndexes[epoch] == nil {
                for position in decisions.indices {
                    try self.checkCancellation(at: position)
                    let decision = decisions[position]
                    guard decision.selectedToken == nil, decision.rule != .barrier, decision.relation != .conflict,
                          !barrierUnitIDs.contains(decision.unitID) else { continue }
                    let ranked = decision.candidates.filter { $0.supportSeconds > policy.comparisonTolerance }
                        .sorted { $0.supportSeconds > $1.supportSeconds }
                    // An indivisible mixture has one foreground owner for reading. This is
                    // deliberately not an independent acoustic assignment or separated text.
                    // Ties are left for participant context rather than decided by slot names.
                    guard let leader = ranked.first,
                          ranked.count == 1 || leader.supportSeconds > ranked[1].supportSeconds + policy.comparisonTolerance
                    else { continue }
                    decisions[position] = decision.choosing(leader.token, rule: .foregroundDominance,
                        background: ranked.dropFirst().map(\.token))
                }
            }
            output.append(contentsOf: decisions)
        }
        try Task.checkCancellation()
        return .init(decisions: output, diagnostics: diagnostics)
    }

    /// Validated half-open interval union. This helper also keeps actual voiced duration separate
    /// from a presentation-owned word envelope in downstream speaker admission.
    static func unionedIntervals(_ intervals: [MeetingSpeakerAttributionInterval]) throws
        -> [MeetingSpeakerAttributionInterval]
    {
        for (position, interval) in intervals.enumerated() {
            try self.checkCancellation(at: position)
            guard MeetingEvidenceInterval.isValid(start: interval.start, end: interval.end) else {
                throw MeetingSpeakerAttributionError.invalidActivity(position)
            }
        }
        return try self.unionValid(intervals)
    }

    private static func validate(
        units: [MeetingFinalTextUnit], activity: [MeetingBackendSpeakerActivity], barriers: Set<String>,
        epochBarriers: Set<MeetingAnalysisEpochID>,
        contextualBarriers: [MeetingSpeakerAttributionContextBarrier]
    ) throws {
        var ids = Set<String>()
        for unit in units {
            try Task.checkCancellation()
            guard !unit.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, ids.insert(unit.id).inserted else {
                throw MeetingSpeakerAttributionError.duplicateUnitID(unit.id)
            }
            guard MeetingEvidenceInterval.isValid(start: unit.analysisStart, end: unit.analysisEnd),
                  unit.analysisEpochID.trackID == unit.trackID,
                  self.valid(epoch: unit.analysisEpochID)
            else { throw MeetingSpeakerAttributionError.invalidUnit(unit.id) }
            let tokens = unit.speaker.tokens
            if case .ambiguous = unit.speaker, tokens.count < 2 {
                throw MeetingSpeakerAttributionError.invalidTokenScope(unit.id)
            }
            guard Set(tokens).count == tokens.count,
                  tokens.allSatisfy({ self.valid(token: $0) && $0.analysisEpochID == unit.analysisEpochID })
            else { throw MeetingSpeakerAttributionError.invalidTokenScope(unit.id) }
        }
        for (position, entry) in activity.enumerated() {
            try Task.checkCancellation()
            guard self.valid(token: entry.token), MeetingEvidenceInterval.isValid(start: entry.start, end: entry.end)
            else { throw MeetingSpeakerAttributionError.invalidActivity(position) }
        }
        if let unknown = barriers.subtracting(ids).sorted().first {
            throw MeetingSpeakerAttributionError.unknownBarrierUnit(unknown)
        }
        for (position, barrier) in contextualBarriers.enumerated() {
            try self.checkCancellation(at: position)
            guard self.valid(epoch: barrier.analysisEpochID),
                  MeetingEvidenceInterval.isValid(start: barrier.interval.start, end: barrier.interval.end)
            else { throw MeetingSpeakerAttributionError.invalidContextBarrier(position) }
        }
        guard epochBarriers.allSatisfy({ self.valid(epoch: $0) }) else {
            throw MeetingSpeakerAttributionError.invalidBarrierEpoch
        }
    }

    private static func valid(epoch: MeetingAnalysisEpochID) -> Bool { epoch.ordinal >= 0 && epoch.generation >= 0 }
    private static func valid(token: Token) -> Bool { self.valid(epoch: token.analysisEpochID) && !token.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private static func epochBefore(_ lhs: MeetingAnalysisEpochID, _ rhs: MeetingAnalysisEpochID) -> Bool {
        if lhs.trackID != rhs.trackID { return lhs.trackID.uuidString < rhs.trackID.uuidString }
        if lhs.ordinal != rhs.ordinal { return lhs.ordinal < rhs.ordinal }
        return lhs.generation < rhs.generation
    }

    private static func tokenBefore(_ lhs: Token, _ rhs: Token) -> Bool {
        if lhs.analysisEpochID != rhs.analysisEpochID { return self.epochBefore(lhs.analysisEpochID, rhs.analysisEpochID) }
        return lhs.label < rhs.label
    }

    private static func unitBefore(_ lhs: MeetingFinalTextUnit, _ rhs: MeetingFinalTextUnit) -> Bool {
        if lhs.analysisStart != rhs.analysisStart { return lhs.analysisStart < rhs.analysisStart }
        if lhs.analysisEnd != rhs.analysisEnd { return lhs.analysisEnd < rhs.analysisEnd }
        return lhs.id < rhs.id
    }

    private static func unionValid(_ intervals: [Interval]) throws -> [Interval] {
        let sorted = try self.sorted(intervals) { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        var output: [Interval] = []
        for (position, value) in sorted.enumerated() {
            try self.checkCancellation(at: position)
            if let last = output.last, value.start <= last.end {
                output[output.count - 1] = .init(start: last.start, end: max(last.end, value.end))
            } else { output.append(value) }
        }
        return output
    }

    /// Unioned intervals are disjoint and ordered by both start and end. Every cue path needs
    /// only one lower-bound search, independent of how many earlier coverage gaps exist.
    struct ContextBarrierIndex {
        let intervals: [MeetingSpeakerAttributionInterval]

        func intersects(start: Double, end: Double) -> Bool {
            let low = self.intervals.partitioningIndex { $0.end > start }
            return low < self.intervals.count && self.intervals[low].start < end
        }
    }

    private static func makeContextBarrierIndexes(_ barriers: [MeetingSpeakerAttributionContextBarrier]) throws
        -> [MeetingAnalysisEpochID: ContextBarrierIndex]
    {
        var intervals: [MeetingAnalysisEpochID: [Interval]] = [:]
        for (position, barrier) in barriers.enumerated() {
            try self.checkCancellation(at: position)
            intervals[barrier.analysisEpochID, default: []].append(barrier.interval)
        }
        var indexes: [MeetingAnalysisEpochID: ContextBarrierIndex] = [:]
        for (epoch, values) in intervals {
            try Task.checkCancellation()
            indexes[epoch] = .init(intervals: try self.unionValid(values))
        }
        try Task.checkCancellation()
        return indexes
    }

    private struct IndexedActivity {
        let token: Token
        let interval: Interval
    }

    /// Static augmented interval tree, shared by all voices in one epoch. A growing number of
    /// sequential voices does not cause one binary search per voice per word.
    private struct ActivityIndex {
        struct Node { let entry: IndexedActivity; let left: Int?; let right: Int?; let maximumEnd: Double }
        let entries: [IndexedActivity]
        let byToken: [Token: [Interval]]
        let nodes: [Node]
        let root: Int?

        init(entries: [IndexedActivity]) throws {
            self.entries = try MeetingSpeakerAttribution.sorted(entries) {
                if $0.interval.start != $1.interval.start { return $0.interval.start < $1.interval.start }
                if $0.interval.end != $1.interval.end { return $0.interval.end < $1.interval.end }
                return MeetingSpeakerAttribution.tokenBefore($0.token, $1.token)
            }
            var byToken: [Token: [Interval]] = [:]
            for (position, entry) in self.entries.enumerated() {
                try MeetingSpeakerAttribution.checkCancellation(at: position)
                byToken[entry.token, default: []].append(entry.interval)
            }
            self.byToken = byToken
            var nodes: [Node] = []
            let values = self.entries
            func build(_ low: Int, _ high: Int) throws -> Int? {
                try MeetingSpeakerAttribution.checkCancellation(at: nodes.count)
                guard low < high else { return nil }
                let middle = low + (high - low) / 2
                let left = try build(low, middle)
                let right = try build(middle + 1, high)
                let end = max(values[middle].interval.end,
                              max(left.map { nodes[$0].maximumEnd } ?? 0, right.map { nodes[$0].maximumEnd } ?? 0))
                nodes.append(.init(entry: values[middle], left: left, right: right, maximumEnd: end))
                return nodes.count - 1
            }
            self.root = try build(0, values.count)
            self.nodes = nodes
            try Task.checkCancellation()
        }

        func query(start: Double, end: Double, diagnostics: inout MeetingSpeakerAttributionDiagnostics) throws -> [IndexedActivity] {
            diagnostics.intervalQueryCount += 1
            var result: [IndexedActivity] = []
            func visit(_ position: Int?) throws {
                try MeetingSpeakerAttribution.checkCancellation(at: diagnostics.visitedIntervalNodeCount)
                guard let position else { return }
                diagnostics.visitedIntervalNodeCount += 1
                let node = self.nodes[position]
                guard node.maximumEnd > start else { return }
                try visit(node.left)
                guard node.entry.interval.start < end else { return }
                if node.entry.interval.end > start { result.append(node.entry) }
                try visit(node.right)
            }
            try visit(self.root)
            diagnostics.returnedIntervalCount += result.count
            try Task.checkCancellation()
            return result
        }

        /// Full connected bout rather than its word-clipped remnant. Expansion stops as soon as
        /// the configured duration fails, so an hours-long fragmented speaker cannot rescan it.
        func briefBout(token: Token, start: Double, end: Double, policy: MeetingSpeakerAttributionPolicy) throws -> Interval? {
            let values = self.byToken[token] ?? []
            let low = values.partitioningIndex { $0.end > start }
            guard low < values.count, values[low].start < end else { return nil }
            var iterations = 0
            var first = low, last = low
            var result = values[low]
            guard result.duration <= policy.maximumBriefInterruptionSeconds + policy.comparisonTolerance else { return nil }
            while first > 0, result.start - values[first - 1].end <= policy.maximumBriefInterruptionGapSeconds + policy.comparisonTolerance {
                try MeetingSpeakerAttribution.checkCancellation(at: iterations); iterations += 1
                first -= 1
                result = .init(start: values[first].start, end: result.end)
                guard result.duration <= policy.maximumBriefInterruptionSeconds + policy.comparisonTolerance else { return nil }
            }
            while last + 1 < values.count,
                  values[last + 1].start - result.end <= policy.maximumBriefInterruptionGapSeconds + policy.comparisonTolerance {
                try MeetingSpeakerAttribution.checkCancellation(at: iterations); iterations += 1
                last += 1
                result = .init(start: result.start, end: values[last].end)
                guard result.duration <= policy.maximumBriefInterruptionSeconds + policy.comparisonTolerance else { return nil }
            }
            // Two separate bouts within one word have ambiguous conversational roles.
            guard last + 1 == values.count || values[last + 1].start >= end else { return nil }
            var support = 0.0
            for interval in values[first...last] {
                try MeetingSpeakerAttribution.checkCancellation(at: iterations); iterations += 1
                support += interval.duration
            }
            guard support + policy.comparisonTolerance >= policy.minimumInterruptionSupportSeconds else { return nil }
            return result
        }
    }

    private static func makeIndexes(
        activity: [MeetingBackendSpeakerActivity], diagnostics: inout MeetingSpeakerAttributionDiagnostics
    ) throws -> [MeetingAnalysisEpochID: ActivityIndex] {
        var grouped: [Token: [Interval]] = [:]
        for (position, value) in activity.enumerated() {
            try self.checkCancellation(at: position)
            grouped[value.token, default: []].append(.init(start: value.start, end: value.end))
        }
        var entries: [MeetingAnalysisEpochID: [IndexedActivity]] = [:]
        for (token, values) in grouped {
            try Task.checkCancellation()
            let intervals = try self.unionValid(values)
            diagnostics.normalizedIntervalCount += intervals.count
            for (position, interval) in intervals.enumerated() {
                try self.checkCancellation(at: position)
                entries[token.analysisEpochID, default: []].append(.init(token: token, interval: interval))
            }
        }
        var indexes: [MeetingAnalysisEpochID: ActivityIndex] = [:]
        for (epoch, values) in entries {
            try Task.checkCancellation()
            indexes[epoch] = try ActivityIndex(entries: values)
        }
        try Task.checkCancellation()
        return indexes
    }

    private static func acousticDecision(
        unit: MeetingFinalTextUnit, entries: [IndexedActivity], hasActivity: Bool,
        policy: MeetingSpeakerAttributionPolicy, fingerprint: String, barrier: Bool
    ) throws -> Decision {
        let grouped = Dictionary(grouping: entries, by: \.token)
        let tokens = Set(grouped.keys).union(unit.speaker.tokens).sorted(by: self.tokenBefore)
        // Membership is relative to actual unioned acoustic support, never the ASR envelope.
        // A whole 40 ms word inside a validated voice remains useful, while a 5 ms second voice
        // beside 500 ms of another voice can be retained as suppressed residual evidence.
        let active = try self.unionValid(entries.map {
            .init(start: max($0.interval.start, unit.analysisStart), end: min($0.interval.end, unit.analysisEnd))
        }).reduce(0) { $0 + $1.duration }
        let noiseThreshold = min(policy.maximumCandidateNoiseSeconds,
                                 policy.maximumCandidateNoiseActiveFraction * active)
        let candidates = try tokens.map { token -> MeetingSpeakerAttributionCandidateSupport in
            try Task.checkCancellation()
            let intervals = try self.unionValid((grouped[token] ?? []).map {
                .init(start: max($0.interval.start, unit.analysisStart), end: min($0.interval.end, unit.analysisEnd))
            })
            let support = intervals.reduce(0) { $0 + $1.duration }
            return .init(token: token, intervals: intervals, supportSeconds: support,
                         isSuppressed: support + policy.comparisonTolerance < noiseThreshold || support <= policy.comparisonTolerance)
        }
        let rawPositive = candidates.filter { $0.supportSeconds > 0 }
        let positive = rawPositive.filter { $0.supportSeconds > policy.comparisonTolerance }
        let eligible = candidates.filter { !$0.isSuppressed }
        let intersections = try self.intersections(candidates: rawPositive)
        let conflict = hasActivity && unit.speaker.tokens.contains { token in
            !rawPositive.contains { $0.token == token }
        }
        let relation: MeetingSpeakerAttributionRelation = conflict ? .conflict
            : positive.isEmpty ? .none : positive.count == 1 ? .single
            : intersections.contains { $0.interval.duration > policy.comparisonTolerance } ? .simultaneous : .consecutive
        var selected: Token?
        var rule: MeetingSpeakerAttributionRule
        if barrier { rule = .barrier }
        else if !hasActivity {
            if case let .assigned(token) = unit.speaker { selected = token }
            rule = .rawOnly
        } else if conflict { rule = .conflict }
        else if eligible.count == 1, positive.count <= 2 {
            selected = eligible[0].token
            rule = positive.count > 1 ? .residualSuppression : .singleAcousticSupport
        } else if eligible.isEmpty {
            if case let .assigned(token) = unit.speaker { selected = token; rule = .rawAssigned }
            else { rule = .insufficientSupport }
        } else if positive.count == 2, eligible.count == 2, relation == .simultaneous,
                  unit.precision == .word, policy.enableDominance, active > 0 {
            let ranked = eligible.sorted { $0.supportSeconds > $1.supportSeconds }
            let leader = ranked[0], runner = ranked[1]
            if leader.supportSeconds > runner.supportSeconds + policy.comparisonTolerance,
               leader.supportSeconds / active + policy.comparisonTolerance >= policy.dominanceMinLeaderFraction,
               runner.supportSeconds / active <= policy.dominanceMaxRunnerFraction + policy.comparisonTolerance,
               leader.supportSeconds / runner.supportSeconds + policy.comparisonTolerance >= policy.dominanceMinRatio {
                selected = leader.token; rule = .acousticDominance
            } else { rule = .ambiguous }
        } else { rule = .ambiguous }
        // An utterance can encompass several successive people; its text cannot be subdivided
        // without real word timing, even when one candidate happens to have more support.
        if unit.precision == .utterance, positive.count > 1, !barrier { selected = nil; rule = conflict ? .conflict : .ambiguous }
        return .init(unitID: unit.id, rawAssignment: unit.speaker, candidates: candidates,
                     activeSupportSeconds: active, simultaneousIntervals: intersections, relation: relation,
                     selectedToken: selected, rule: rule, cueUnitIDs: [], backgroundTokens: [],
                     policyVersion: policy.schemaVersion, policyFingerprint: fingerprint)
    }

    private static func intersections(candidates: [MeetingSpeakerAttributionCandidateSupport])
        throws -> [MeetingSpeakerAttributionIntersection]
    {
        struct Event { let time: Double; let token: Token; let isStart: Bool }
        var events: [Event] = []
        for candidate in candidates {
            try Task.checkCancellation()
            for interval in candidate.intervals {
                try self.checkCancellation(at: events.count)
                events.append(.init(time: interval.start, token: candidate.token, isStart: true))
                events.append(.init(time: interval.end, token: candidate.token, isStart: false))
            }
        }
        events = try self.sorted(events) {
            if $0.time != $1.time { return $0.time < $1.time }
            if $0.isStart != $1.isStart { return !$0.isStart }
            return self.tokenBefore($0.token, $1.token)
        }
        var active = Set<Token>(), previous: Double?, result: [MeetingSpeakerAttributionIntersection] = []
        for (position, event) in events.enumerated() {
            try self.checkCancellation(at: position)
            if let previous, event.time > previous, active.count > 1 {
                let tokens = active.sorted(by: self.tokenBefore)
                if let last = result.last, last.tokens == tokens, last.interval.end == previous {
                    result[result.count - 1] = .init(tokens: tokens, interval: .init(start: last.interval.start, end: event.time))
                } else { result.append(.init(tokens: tokens, interval: .init(start: previous, end: event.time))) }
            }
            if event.isStart { active.insert(event.token) } else { active.remove(event.token) }
            previous = event.time
        }
        return result
    }

    private static func isOriginalAnchor(unit: MeetingFinalTextUnit, decision: Decision,
                                         policy: MeetingSpeakerAttributionPolicy) -> Bool {
        guard unit.precision == .word, case let .assigned(token) = unit.speaker,
              decision.selectedToken == token else { return false }
        if policy.enableIndependentAcousticAnchors {
            // acousticDecision already validated the existing noise/dominance thresholds.
            // Require the selected native token's real unsuppressed support; contextual or
            // raw-only selections can never bootstrap another contextual choice.
            return decision.rule.isIndependentAcousticSelection
                && decision.candidates.contains { $0.token == token && !$0.isSuppressed
                    && $0.supportSeconds > policy.comparisonTolerance }
        }
        guard decision.rule == .singleAcousticSupport,
              decision.relation == .single,
              decision.candidates.filter({ $0.supportSeconds > policy.comparisonTolerance }).count == 1
        else { return false }
        return true
    }

    /// An overlapping cluster is a contextual barrier, regardless of ID sort order. Words are
    /// still individually described, but equal or nested envelopes never establish chronology.
    private static func overlappingUnits(_ units: [MeetingFinalTextUnit], tolerance: Double) throws -> Set<String> {
        let blocked = try self.overlappingIntervalIndices(units.map {
            .init(start: $0.analysisStart, end: $0.analysisEnd)
        }, tolerance: tolerance, checkpoint: { try self.checkCancellation(at: $0) })
        return Set(blocked.map { units[$0].id })
    }

    /// Chronologically sorted intervals can overlap an earlier enclosing envelope even when
    /// adjacent rows merely touch. Mark the complete overlap cluster in one linear sweep.
    /// Reading old archives uses this same safety boundary without inventing native text units.
    static func overlappingIntervalIndices(
        _ intervals: [MeetingSpeakerAttributionInterval], tolerance: Double,
        checkpoint: (Int) throws -> Void
    ) rethrows -> Set<Int> {
        var blocked = Set<Int>(), cluster: [Int] = [], maximumEnd = -Double.infinity
        var clusterIsBlocked = false
        for (position, interval) in intervals.enumerated() {
            try checkpoint(position)
            if interval.start < maximumEnd - tolerance {
                if !clusterIsBlocked { blocked.formUnion(cluster); clusterIsBlocked = true }
                blocked.insert(position)
                maximumEnd = max(maximumEnd, interval.end)
            } else { cluster = [position]; maximumEnd = interval.end; clusterIsBlocked = false }
        }
        return blocked
    }

    private static func canContextualize(
        _ unit: MeetingFinalTextUnit, _ decision: Decision, blocked: Set<String>,
        policy: MeetingSpeakerAttributionPolicy
    ) -> Bool {
        guard unit.precision == .word, !blocked.contains(unit.id), decision.selectedToken == nil,
              decision.rule != .barrier, decision.relation != .conflict else { return false }
        // New reading ownership also reuses the incoming-speaker rule for an unresolved
        // mixed word. The caller still requires every positive candidate to match an anchor.
        if policy.enableMainSpeakerContinuation, decision.selectedToken == nil, decision.rule == .ambiguous { return true }
        guard case .unassigned = unit.speaker,
              decision.relation == .none || decision.relation == .single,
              decision.candidates.allSatisfy(\.isSuppressed)
        else { return false }
        return true
    }

    /// An opening CTC emission can precede the actual onset of its word. Its frame interval
    /// cannot veto the independently supported turn that follows inside the same ASR call.
    /// This records a contextual link, never a fabricated word duration or acoustic identity.
    /// Only original adjacent source indices qualify: filtering, privacy and window changes
    /// cannot turn a later word into a new opening or let an inferred word sponsor another.
    private static func resolveEmissionOnsets(
        units: [MeetingFinalTextUnit], decisions: inout [Decision], anchors: [Bool],
        temporalBarriers: Set<String>, contextBarriers: ContextBarrierIndex?, index: ActivityIndex,
        policy: MeetingSpeakerAttributionPolicy, diagnostics: inout MeetingSpeakerAttributionDiagnostics
    ) throws {
        guard units.count >= 2 else { return }
        for position in 0..<(units.count - 1) {
            try self.checkCancellation(at: position)
            let opening = units[position], following = units[position + 1]
            let decision = decisions[position], anchor = decisions[position + 1]
            guard opening.precision == .word, following.precision == .word,
                  let source = opening.wordTimingProvenance, source.hasValidSourceContext,
                  source.basis == .tokenEmission, source.sourceWordIndex == 0,
                  let nextSource = following.wordTimingProvenance, nextSource.hasValidSourceContext,
                  nextSource.basis == .tokenEmission, nextSource.sourceWordIndex == 1,
                  source.sourceWindowID == nextSource.sourceWindowID,
                  case .unassigned = opening.speaker,
                  decision.selectedToken == nil, decision.rule != .barrier,
                  decision.relation == .none, decision.activeSupportSeconds <= policy.comparisonTolerance,
                  anchors[position + 1], anchor.rule.isIndependentAcousticSelection,
                  let token = anchor.selectedToken,
                  !temporalBarriers.contains(opening.id), !temporalBarriers.contains(following.id),
                  opening.analysisEnd - opening.analysisStart <= policy.maximumUnknownRunSeconds,
                  following.analysisStart >= opening.analysisEnd - policy.comparisonTolerance,
                  following.analysisEnd - opening.analysisEnd <= policy.maximumEmissionContextSeconds + policy.comparisonTolerance,
                  contextBarriers?.intersects(start: opening.analysisStart, end: following.analysisEnd) != true
            else { continue }
            let path = try index.query(start: opening.analysisStart, end: following.analysisEnd,
                                       diagnostics: &diagnostics)
            // Even a brief real second voice vetoes the link. A dominant label on the next
            // word alone is not permission to move an intervening participant's speech.
            guard !path.contains(where: {
                $0.token != token && min($0.interval.end, following.analysisEnd)
                    - max($0.interval.start, opening.analysisStart) > policy.comparisonTolerance
            }) else { continue }
            decisions[position] = decision.choosing(token, rule: .incomingSpeaker, cues: [following.id])
        }
    }

    /// Shared chronological admission for a gap between two independent anchors. This checks
    /// timing only, never identities, acoustic evidence or native word precision. Callers establish
    /// same-speaker identity from the original anchors. Matching anchors may redistribute the
    /// existing total budget across pauses; the unknown span keeps its independent cap. Historical
    /// reading projections reuse these bounds without manufacturing canonical evidence.
    static func admitsNeighborRun(
        _ intervals: [MeetingSpeakerAttributionInterval], policy: MeetingSpeakerAttributionPolicy,
        sameSpeaker: Bool = false
    ) -> Bool {
        guard intervals.count >= 3, policy.enableNeighborResolution,
              intervals.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start }),
              self.admitsNeighborSpan(before: intervals[0], first: intervals[1],
                  last: intervals[intervals.count - 2], afterStart: intervals[intervals.count - 1].start,
                  policy: policy, sameSpeaker: sameSpeaker)
        else { return false }
        let sharesPauseBudget = sameSpeaker && policy.enableSameSpeakerPauseResolution
        for index in 1..<intervals.count {
            let gap = intervals[index].start - intervals[index - 1].end
            guard gap >= -policy.comparisonTolerance,
                  sharesPauseBudget || gap <= policy.maximumNeighborGapSeconds + policy.comparisonTolerance
            else { return false }
        }
        return true
    }

    /// Constant-time envelope bounds shared by direct admission and indexed continuation.
    /// Callers separately validate every row and the gaps within the proposed cue window.
    private static func admitsNeighborSpan(
        before: Interval, first: Interval, last: Interval, afterStart: Double,
        policy: MeetingSpeakerAttributionPolicy, sameSpeaker: Bool
    ) -> Bool {
        guard last.end - first.start <= policy.maximumUnknownRunSeconds + policy.comparisonTolerance else { return false }
        return !(sameSpeaker && policy.enableSameSpeakerPauseResolution)
            || afterStart - before.end <= policy.maximumUnknownRunSeconds + 2 * policy.maximumNeighborGapSeconds
                + policy.comparisonTolerance
    }

    /// Indexes refer to the caller's immutable, chronologically ordered source rows. The
    /// projection can therefore reuse this timing rule with canonical tokens or saved identities.
    struct ContinuationRun: Equatable, Sendable {
        let first: Int
        let last: Int
        let before: Int
        let after: Int
    }

    /// Shared presentation ownership for a short mixed/interruption run between the same
    /// independent original speaker. Callers establish native precision, evidence eligibility,
    /// source/epoch scope, manual-edit protection and contextual barriers. Unknown words may
    /// accompany a mixed word. An independent nonmixed reply ends the pending bout under
    /// the current policy; frozen older policies can still enclose clean words. An
    /// unknown-only run or a clean reply cannot activate this rule. The latest original
    /// clean anchor before the first interruption owns the pending bout; an older matching
    /// speaker cannot claim a newer speaker's interruption. Prefix counts keep admission linear.
    /// Accepted windows retire their interior anchors. Barriers or an expired window reset the
    /// pending owner before later bouts can begin. Original evidence remains untouched.
    static func continuingSpeakerRuns<Identity: Hashable & Sendable>(
        intervals: [MeetingSpeakerAttributionInterval], candidates: [Bool], interruptions: [Bool],
        anchorIdentities: [Identity?], policy: MeetingSpeakerAttributionPolicy
    ) throws -> [ContinuationRun] {
        try Task.checkCancellation()
        guard policy.enableMainSpeakerContinuation, policy.enableNeighborResolution, intervals.count >= 3,
              candidates.count == intervals.count, interruptions.count == intervals.count,
              anchorIdentities.count == intervals.count else { return [] }
        for position in intervals.indices {
            try self.checkCancellation(at: position)
            let interval = intervals[position]
            guard MeetingEvidenceInterval.isValid(start: interval.start, end: interval.end),
                  position == 0 || interval.start >= intervals[position - 1].start else { return [] }
        }
        let blocked = try self.overlappingIntervalIndices(intervals, tolerance: policy.comparisonTolerance,
            checkpoint: { try self.checkCancellation(at: $0) })
        var invalidPrefix = [0], interruptionPrefix = [0], invalidGapPrefix = [0]
        invalidPrefix.reserveCapacity(intervals.count + 1)
        interruptionPrefix.reserveCapacity(intervals.count + 1)
        invalidGapPrefix.reserveCapacity(intervals.count + 1)
        for position in intervals.indices {
            try self.checkCancellation(at: position)
            let eligible = candidates[position] && !blocked.contains(position)
            invalidPrefix.append(invalidPrefix[position] + (eligible ? 0 : 1))
            interruptionPrefix.append(interruptionPrefix[position] + (interruptions[position] ? 1 : 0))
            var invalidGap = false
            if position > 0 {
                let gap = intervals[position].start - intervals[position - 1].end
                invalidGap = gap < -policy.comparisonTolerance || gap > policy.maximumNeighborGapSeconds + policy.comparisonTolerance
            }
            invalidGapPrefix.append(invalidGapPrefix[position] + (invalidGap ? 1 : 0))
        }
        func canAwaitReturn(before: Int, through last: Int) -> Bool {
            invalidPrefix[last + 1] == invalidPrefix[before + 1]
                && (policy.enableSameSpeakerPauseResolution || invalidGapPrefix[last + 1] == invalidGapPrefix[before + 1])
                && self.admitsNeighborSpan(before: intervals[before], first: intervals[before + 1],
                    last: intervals[last], afterStart: intervals[last].end, policy: policy, sameSpeaker: true)
        }
        var result: [ContinuationRun] = [], latestAnchor: Int?, pendingBefore: Int?
        for after in intervals.indices {
            try self.checkCancellation(at: after)
            let isAnchor = anchorIdentities[after] != nil && !blocked.contains(after)
            if let before = pendingBefore {
                // A real independently supported turn is not an uncertainty island. Even
                // one short word can be a reply; mixed context before or after it cannot
                // transfer its ownership to a returning participant. Keep mixed acoustic
                // selections eligible for the conservative continuation convention.
                if policy.preserveIndependentSpeakerTurns, isAnchor, !interruptions[after],
                   anchorIdentities[after] != anchorIdentities[before] {
                    pendingBefore = nil
                    latestAnchor = after
                    continue
                }
                if isAnchor, anchorIdentities[after] == anchorIdentities[before] {
                    if after > before + 1, invalidPrefix[after] == invalidPrefix[before + 1],
                       interruptionPrefix[after] > interruptionPrefix[before + 1],
                       self.admitsNeighborSpan(before: intervals[before], first: intervals[before + 1],
                           last: intervals[after - 1], afterStart: intervals[after].start, policy: policy, sameSpeaker: true),
                       policy.enableSameSpeakerPauseResolution || invalidGapPrefix[after + 1] == invalidGapPrefix[before + 1] {
                        result.append(.init(first: before + 1, last: after - 1, before: before, after: after))
                    }
                    pendingBefore = nil
                    latestAnchor = after
                    continue
                }
                if !canAwaitReturn(before: before, through: after) { pendingBefore = nil }
            }
            guard candidates[after], !blocked.contains(after) else {
                pendingBefore = nil
                latestAnchor = isAnchor ? after : nil
                continue
            }
            // A mixed acoustic selection can establish an independent next cue, but first
            // preserve the preceding owner of this interruption. Otherwise its own new
            // anchor would erase the A in A / acoustically dominant B / A.
            if pendingBefore == nil, interruptions[after], let before = latestAnchor, before < after,
               canAwaitReturn(before: before, through: after) { pendingBefore = before }
            if isAnchor { latestAnchor = after }
        }
        try Task.checkCancellation()
        return result
    }

    private static func resolveMainSpeakerContinuation(
        units: [MeetingFinalTextUnit], decisions: inout [Decision], anchors: [Bool],
        temporalBarriers: Set<String>, contextBarriers: ContextBarrierIndex?,
        policy: MeetingSpeakerAttributionPolicy
    ) throws {
        var candidates: [Bool] = [], interruptions: [Bool] = []
        candidates.reserveCapacity(units.count); interruptions.reserveCapacity(units.count)
        for position in units.indices {
            try self.checkCancellation(at: position)
            let unit = units[position], decision = decisions[position]
            let isMixed: Bool
            if case .ambiguous = decision.rawAssignment { isMixed = true }
            else { isMixed = decision.relation == .simultaneous || decision.rule == .briefInterruption }
            let eligible = unit.precision == .word && !temporalBarriers.contains(unit.id)
                && decision.rule != .barrier && decision.relation != .conflict
            candidates.append(eligible)
            interruptions.append(eligible && isMixed)
        }
        let runs = try self.continuingSpeakerRuns(
            intervals: units.map { .init(start: $0.analysisStart, end: $0.analysisEnd) },
            candidates: candidates, interruptions: interruptions,
            anchorIdentities: decisions.indices.map { anchors[$0] ? decisions[$0].selectedToken : nil }, policy: policy
        )
        for run in runs {
            try Task.checkCancellation()
            let start = units[run.before].analysisStart, end = units[run.after].analysisEnd
            guard let main = decisions[run.before].selectedToken,
                  contextBarriers?.intersects(start: start, end: end) != true else { continue }
            // This is an explicit reading convention, not a claim about which participant
            // spoke a mixed word. Any number of original candidates remains in the evidence.
            let cues = [units[run.before].id, units[run.after].id]
            for position in run.first...run.last {
                try self.checkCancellation(at: position)
                decisions[position] = decisions[position].choosing(main, rule: .mainSpeakerContinuation, cues: cues)
            }
        }
    }

    /// Canonical and reading consumers share run bounds and original-candidate admission.
    /// Anchors are supplied from independent acoustic evidence, never this pass's output.
    /// No support durations or word timestamps are manufactured for a reading projection.
    static func neighborRuns<Identity: Hashable & Sendable>(
        intervals: [MeetingSpeakerAttributionInterval], eligible: [Bool],
        anchorIdentities: [Identity?], candidateIdentities: [Set<Identity>],
        policy: MeetingSpeakerAttributionPolicy
    ) throws -> [ContinuationRun] {
        guard policy.enableNeighborResolution, intervals.count >= 3,
              eligible.count == intervals.count, anchorIdentities.count == intervals.count,
              candidateIdentities.count == intervals.count else { return [] }
        var result: [ContinuationRun] = [], position = 0
        while position < intervals.count {
            try self.checkCancellation(at: position)
            guard eligible[position] else { position += 1; continue }
            let first = position
            while position < intervals.count, eligible[position] {
                try self.checkCancellation(at: position); position += 1
            }
            let last = position - 1
            guard first > 0, position < intervals.count,
                  let previous = anchorIdentities[first - 1], let next = anchorIdentities[position],
                  self.admitsNeighborRun(Array(intervals[(first - 1)...position]), policy: policy, sameSpeaker: previous == next),
                  (first...last).allSatisfy({ candidateIdentities[$0].allSatisfy { $0 == previous || $0 == next } })
            else { continue }
            result.append(.init(first: first, last: last, before: first - 1, after: position))
        }
        return result
    }

    private static func resolveNeighbors(
        units: [MeetingFinalTextUnit], decisions: inout [Decision], anchors: [Bool],
        temporalBarriers: Set<String>, contextBarriers: ContextBarrierIndex?,
        policy: MeetingSpeakerAttributionPolicy
    ) throws {
        let runs = try self.neighborRuns(intervals: units.map { .init(start: $0.analysisStart, end: $0.analysisEnd) },
            eligible: units.indices.map { self.canContextualize(units[$0], decisions[$0], blocked: temporalBarriers, policy: policy) },
            anchorIdentities: units.indices.map { anchors[$0] ? decisions[$0].selectedToken : nil },
            candidateIdentities: decisions.map { Set($0.candidates.filter { $0.supportSeconds > policy.comparisonTolerance }.map(\.token)) },
            policy: policy)
        for run in runs {
            try Task.checkCancellation()
            let first = run.first, last = run.last, position = run.after
            guard let previous = decisions[run.before].selectedToken, let next = decisions[run.after].selectedToken,
                  contextBarriers?.intersects(start: units[run.before].analysisStart,
                                              end: units[run.after].analysisEnd) != true else { continue }
            let cues = [units[first - 1].id, units[position].id]
            for index in first...last {
                var token = next
                var rule: MeetingSpeakerAttributionRule = previous == next ? .neighborAgreement : .incomingSpeaker
                let outgoing = decisions[index].candidates.filter { $0.supportSeconds > policy.comparisonTolerance }
                // Apply an outgoing tail only to the word that actually contains that tail.
                // Later unsupported words in the same run do not inherit its local evidence.
                if previous != next, !outgoing.isEmpty,
                   outgoing.allSatisfy({ $0.token == previous }),
                   let firstSupport = outgoing.flatMap(\.intervals).map(\.start).min(),
                   let lastSupport = outgoing.flatMap(\.intervals).map(\.end).max(),
                   firstSupport - units[index].analysisStart <= policy.maximumBoundaryResidualSeconds + policy.comparisonTolerance,
                   lastSupport - units[index].analysisStart <= policy.maximumBoundaryResidualSeconds + policy.comparisonTolerance {
                    token = previous; rule = .boundaryContinuation
                }
                decisions[index] = decisions[index].choosing(token, rule: rule, cues: cues)
            }
        }
    }

    private static func resolveInterruptions(
        units: [MeetingFinalTextUnit], decisions: inout [Decision], anchors: [Bool],
        temporalBarriers: Set<String>, contextBarriers: ContextBarrierIndex?,
        index: ActivityIndex, policy: MeetingSpeakerAttributionPolicy,
        diagnostics: inout MeetingSpeakerAttributionDiagnostics
    ) throws {
        var position = 0
        while position < units.count {
            try Task.checkCancellation()
            let first = position
            let firstDecision = decisions[first]
            let pair = Set(firstDecision.candidates.filter { $0.supportSeconds > policy.comparisonTolerance }.map(\.token))
            guard first > 0, anchors[first - 1], firstDecision.relation == .simultaneous,
                  firstDecision.rule != .barrier, pair.count == 2,
                  !temporalBarriers.contains(units[first].id),
                  let main = decisions[first - 1].selectedToken, pair.contains(main),
                  let other = pair.first(where: { $0 != main })
            else { position += 1; continue }
            // Consecutive mixed words, and native words wholly spoken by the interrupter, form
            // one bounded conversational bout. Splitting one ASR word does not lose its context.
            var stop = first
            var mixed: [Int] = []
            while stop < units.count {
                let unit = units[stop], decision = decisions[stop]
                let positive = Set(decision.candidates.filter { $0.supportSeconds > policy.comparisonTolerance }.map(\.token))
                guard unit.precision == .word, !temporalBarriers.contains(unit.id),
                      decision.rule != .barrier, decision.relation != .conflict,
                      unit.analysisEnd - units[first].analysisStart <= policy.maximumInterruptionWordSeconds + policy.comparisonTolerance,
                      unit.analysisStart + policy.comparisonTolerance >= units[stop - 1].analysisEnd,
                      unit.analysisStart - units[stop - 1].analysisEnd <= policy.maximumNeighborGapSeconds + policy.comparisonTolerance
                else { break }
                if decision.relation == .simultaneous, positive == pair { mixed.append(stop) }
                else if decision.relation == .single, positive == [other], decision.selectedToken == other { }
                else { break }
                stop += 1
            }
            position = max(first + 1, stop)
            guard !mixed.isEmpty, stop < units.count, anchors[stop],
                  decisions[stop].selectedToken == main,
                  contextBarriers?.intersects(start: units[first - 1].analysisStart,
                                              end: units[stop].analysisEnd) != true,
                  units[stop].analysisStart + policy.comparisonTolerance >= units[stop - 1].analysisEnd,
                  units[stop].analysisStart - units[stop - 1].analysisEnd <= policy.maximumNeighborGapSeconds + policy.comparisonTolerance,
                  let bout = try index.briefBout(token: other, start: units[first].analysisStart,
                                            end: units[stop - 1].analysisEnd, policy: policy),
                  bout.start >= units[first - 1].analysisEnd, bout.end <= units[stop].analysisStart,
                  mixed.allSatisfy({ decisions[$0].simultaneousIntervals.contains { Set($0.tokens) == pair } })
            else { continue }
            let context = try index.query(start: units[first - 1].analysisStart,
                                      end: units[stop].analysisEnd, diagnostics: &diagnostics)
            // Word envelopes may omit a third voice in an ASR gap. Conversational roles use
            // the whole validated context window, not only support clipped to visible words.
            let roleStart = units[first - 1].analysisStart
            let roleEnd = units[stop].analysisEnd
            guard !context.contains(where: {
                !pair.contains($0.token)
                    && min($0.interval.end, roleEnd) - max($0.interval.start, roleStart) > policy.comparisonTolerance
            }) else { continue }
            let mainIntervals = context.filter { $0.token == main }.map(\.interval)
            guard mainIntervals.contains(where: { $0.start < bout.start && $0.end > units[first - 1].analysisStart }),
                  mainIntervals.contains(where: { $0.end > bout.end && $0.start < units[stop].analysisEnd })
            else { continue }
            for mixedIndex in mixed {
                try self.checkCancellation(at: mixedIndex)
                // Bout-level support establishes the conversational role, not ownership of
                // every touched word. Keep residual overlap evidence, but require the same
                // word-relative eligibility used by the acoustic projection before overriding
                // that word. Adjacent eligible words still retain the full bout's context.
                guard decisions[mixedIndex].candidates.contains(where: {
                    $0.token == other && !$0.isSuppressed
                }) else { continue }
                decisions[mixedIndex] = decisions[mixedIndex].choosing(
                    other, rule: .briefInterruption, cues: [units[first - 1].id, units[stop].id], background: [main]
                )
            }
        }
    }
}

extension Array {
    /// The first index whose element satisfies the predicate, for an array already divided by it.
    @inline(__always)
    nonisolated func partitioningIndex(_ predicate: (Element) -> Bool) -> Int {
        var low = 0, high = self.count
        while low < high {
            let middle = low + (high - low) / 2
            if predicate(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
