import Foundation

// Canonical final-output contract from `MEETING_TRANSCRIPTION_IMPLEMENTATION_PLAN.md` §2: timed
// text units (word *or* utterance), each with a stable source ID, exact analysis-span references,
// precision, an anonymous speaker assignment or an explicit ambiguity, and provenance.
//
// Stage C2b1: a unit's bounds are per-track *analysis* time — the gap-removed stream the manifest
// defines — and its provenance is the exact list of manifest analysis spans its audio came from.
// The assembler maps those bounds to presentation time through the referenced spans, exactly once;
// no presentation timestamps exist here to disagree with that mapping.
//
// Validation is split in two on purpose. `validated(against:)` / `validatedForAssembly` prove
// *scope*: every reference names something the frozen plan and manifest actually contain, so a
// violation is a hard error. Timing and provenance *values* are instead classified by
// `quarantineReason(in:)`: a unit with impossible bounds or unverifiable span coverage is not
// thrown away by preflight but quarantined, so the assembler can record exactly one sidecar
// disposition for every input unit (plan §4).
//
// Nothing here creates product speaker IDs, applies echo or admission policy, or writes anything
// durable — that is the assembler's job. Nothing here invents a timestamp or a confidence value
// either: a backend that returns only utterances stays an utterance backend, and absent confidence
// stays `nil`.

/// Version of the encoded canonical-evidence representation. Decoding is fail-closed: an
/// unknown or absent version is an error, never a guess. Version 2 moves text units from
/// session-relative seconds plus chunk references to analysis-time bounds plus exact span IDs;
/// version-1 payloads are rejected, not reinterpreted.
nonisolated enum MeetingBackendEvidenceSchema {
    static let currentVersion = 2
}

nonisolated struct MeetingFinalTranscriptEvidence: Equatable {
    let backendID: MeetingBackendID
    let attemptID: UUID
    let units: [MeetingFinalTextUnit]
    let speakerActivity: [MeetingBackendSpeakerActivity]
    let voiceProfiles: [MeetingSpeakerVoiceProfile]
    /// The diarizer kept one state per track across epoch resets, so an equal slot label in two
    /// epochs of the same track is the same voice.
    let speakerSlotsContinueAcrossEpochs: Bool

    init(
        backendID: MeetingBackendID,
        attemptID: UUID,
        units: [MeetingFinalTextUnit],
        speakerActivity: [MeetingBackendSpeakerActivity] = [],
        voiceProfiles: [MeetingSpeakerVoiceProfile] = [],
        speakerSlotsContinueAcrossEpochs: Bool = false
    ) {
        self.backendID = backendID
        self.attemptID = attemptID
        self.units = units
        self.speakerActivity = speakerActivity
        self.voiceProfiles = voiceProfiles
        self.speakerSlotsContinueAcrossEpochs = speakerSlotsContinueAcrossEpochs
    }
}


nonisolated extension MeetingFinalTranscriptEvidence: Codable {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case backendID
        case attemptID
        case units
        case speakerActivity
        case voiceProfiles
        case speakerSlotsContinueAcrossEpochs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        guard version == MeetingBackendEvidenceSchema.currentVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: container,
                debugDescription: "Unsupported meeting evidence schema version \(version)."
            )
        }
        try self.init(
            backendID: container.decode(MeetingBackendID.self, forKey: .backendID),
            attemptID: container.decode(UUID.self, forKey: .attemptID),
            units: container.decode([MeetingFinalTextUnit].self, forKey: .units),
            speakerActivity: container.decode([MeetingBackendSpeakerActivity].self, forKey: .speakerActivity),
            voiceProfiles: container.decodeIfPresent([MeetingSpeakerVoiceProfile].self, forKey: .voiceProfiles) ?? [],
            speakerSlotsContinueAcrossEpochs: container.decodeIfPresent(
                Bool.self, forKey: .speakerSlotsContinueAcrossEpochs
            ) ?? false
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(MeetingBackendEvidenceSchema.currentVersion, forKey: .schemaVersion)
        try container.encode(self.backendID, forKey: .backendID)
        try container.encode(self.attemptID, forKey: .attemptID)
        try container.encode(self.units, forKey: .units)
        try container.encode(self.speakerActivity, forKey: .speakerActivity)
        if !self.voiceProfiles.isEmpty { try container.encode(self.voiceProfiles, forKey: .voiceProfiles) }
        if self.speakerSlotsContinueAcrossEpochs {
            try container.encode(true, forKey: .speakerSlotsContinueAcrossEpochs)
        }
    }
}

nonisolated enum MeetingBackendEvidenceError: LocalizedError, Equatable {
    case backendMismatch(expected: MeetingBackendID, actual: MeetingBackendID)
    case attemptMismatch(expected: UUID, actual: UUID)
    case emptyUnitID
    case duplicateUnitID(String)
    case emptyText(unitID: String)
    case unsupportedPrecision(unitID: String, precision: MeetingTextUnitPrecision)
    case unknownSourceTrack(unitID: String)
    case missingAnalysisSpans(unitID: String)
    case duplicateAnalysisSpanID(unitID: String)
    case unknownAnalysisSpan(unitID: String)
    case unknownAnalysisEpoch(unitID: String)
    case analysisEpochOutOfScope(unitID: String)
    case invalidAnalysisEpochOrdinal(unitID: String)
    case invalidAnalysisEpochGeneration(unitID: String)
    case speakerTokenOutOfScope(unitID: String)
    case emptySpeakerTokenLabel(unitID: String)
    case invalidAmbiguity(unitID: String)
    case invalidActivityTiming(index: Int)
    case activityTokenOutOfScope(index: Int)
    case activityEpochUnknown(index: Int)
    case invalidActivityEpochOrdinal(index: Int)
    case invalidActivityEpochGeneration(index: Int)
    case emptyActivityTokenLabel(index: Int)
    case activityOutsideEpoch(index: Int)

    var errorDescription: String? {
        switch self {
        case let .backendMismatch(expected, actual):
            return "Evidence came from backend \"\(actual)\" but the plan selected \"\(expected)\"."
        case let .attemptMismatch(expected, actual):
            return "Evidence carries attempt \(actual) but the plan is attempt \(expected)."
        case .emptyUnitID:
            return "A final text unit has an empty identifier."
        case let .duplicateUnitID(id):
            return "Final text unit identifier \"\(id)\" appears more than once."
        case let .emptyText(unitID):
            return "Final text unit \"\(unitID)\" has no text."
        case let .unsupportedPrecision(unitID, precision):
            return "Final text unit \"\(unitID)\" declares \(precision.rawValue) precision, "
                + "which this backend did not declare support for."
        case let .unknownSourceTrack(unitID):
            return "Final text unit \"\(unitID)\" references a track that was not planned."
        case let .missingAnalysisSpans(unitID):
            return "Final text unit \"\(unitID)\" references no analysis span."
        case let .duplicateAnalysisSpanID(unitID):
            return "Final text unit \"\(unitID)\" repeats an analysis span identifier."
        case let .unknownAnalysisSpan(unitID):
            return "Final text unit \"\(unitID)\" references an analysis span the manifest does not record."
        case let .unknownAnalysisEpoch(unitID):
            return "Final text unit \"\(unitID)\" uses an analysis epoch the manifest does not record."
        case let .analysisEpochOutOfScope(unitID):
            return "Final text unit \"\(unitID)\" uses an analysis epoch from another track."
        case let .invalidAnalysisEpochOrdinal(unitID):
            return "Final text unit \"\(unitID)\" uses a negative analysis epoch ordinal."
        case let .invalidAnalysisEpochGeneration(unitID):
            return "Final text unit \"\(unitID)\" uses a negative analysis epoch generation."
        case let .speakerTokenOutOfScope(unitID):
            return "Final text unit \"\(unitID)\" uses a speaker token from another track or epoch."
        case let .emptySpeakerTokenLabel(unitID):
            return "Final text unit \"\(unitID)\" uses an empty speaker-token label."
        case let .invalidAmbiguity(unitID):
            return "Final text unit \"\(unitID)\" reports ambiguity without two distinct candidates."
        case let .invalidActivityTiming(index):
            return "Speaker activity interval \(index) has non-finite or non-positive timing."
        case let .activityTokenOutOfScope(index):
            return "Speaker activity interval \(index) uses a token from an unplanned track."
        case let .activityEpochUnknown(index):
            return "Speaker activity interval \(index) uses an epoch the manifest does not record."
        case let .invalidActivityEpochOrdinal(index):
            return "Speaker activity interval \(index) uses a negative analysis epoch ordinal."
        case let .invalidActivityEpochGeneration(index):
            return "Speaker activity interval \(index) uses a negative analysis epoch generation."
        case let .emptyActivityTokenLabel(index):
            return "Speaker activity interval \(index) uses an empty speaker-token label."
        case let .activityOutsideEpoch(index):
            return "Speaker activity interval \(index) lies outside its analysis epoch."
        }
    }
}

nonisolated extension MeetingFinalTranscriptEvidence {
    /// Scope validation against the frozen plan: identity, uniqueness, declared precisions, and
    /// reference *shape*. A failure here means the evidence talks about something that was never
    /// planned, so it throws. Timing and provenance *values* are deliberately not judged here —
    /// they are quarantined per unit by `quarantineReason(in:)` so assembly can ledger every unit.
    @discardableResult
    func validated(against plan: MeetingBackendPlan) throws -> Self {
        guard self.backendID == plan.backendID else {
            throw MeetingBackendEvidenceError.backendMismatch(expected: plan.backendID, actual: self.backendID)
        }
        guard self.attemptID == plan.attemptID else {
            throw MeetingBackendEvidenceError.attemptMismatch(expected: plan.attemptID, actual: self.attemptID)
        }

        var seenUnitIDs = Set<String>()
        for unit in self.units {
            guard !unit.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MeetingBackendEvidenceError.emptyUnitID
            }
            guard seenUnitIDs.insert(unit.id).inserted else {
                throw MeetingBackendEvidenceError.duplicateUnitID(unit.id)
            }
            guard !unit.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MeetingBackendEvidenceError.emptyText(unitID: unit.id)
            }
            guard plan.declaredFinalPrecisions.contains(unit.precision) else {
                throw MeetingBackendEvidenceError.unsupportedPrecision(unitID: unit.id, precision: unit.precision)
            }
            guard plan.trackKindsByID[unit.trackID] != nil else {
                throw MeetingBackendEvidenceError.unknownSourceTrack(unitID: unit.id)
            }
            guard !unit.analysisSpanIDs.isEmpty else {
                throw MeetingBackendEvidenceError.missingAnalysisSpans(unitID: unit.id)
            }
            guard Set(unit.analysisSpanIDs).count == unit.analysisSpanIDs.count else {
                throw MeetingBackendEvidenceError.duplicateAnalysisSpanID(unitID: unit.id)
            }
            guard unit.analysisEpochID.trackID == unit.trackID else {
                throw MeetingBackendEvidenceError.analysisEpochOutOfScope(unitID: unit.id)
            }
            guard unit.analysisEpochID.ordinal >= 0 else {
                throw MeetingBackendEvidenceError.invalidAnalysisEpochOrdinal(unitID: unit.id)
            }
            guard unit.analysisEpochID.generation >= 0 else {
                throw MeetingBackendEvidenceError.invalidAnalysisEpochGeneration(unitID: unit.id)
            }
            guard unit.speaker.tokens.allSatisfy({ $0.analysisEpochID == unit.analysisEpochID }) else {
                throw MeetingBackendEvidenceError.speakerTokenOutOfScope(unitID: unit.id)
            }
            guard unit.speaker.tokens.allSatisfy({
                !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }) else {
                throw MeetingBackendEvidenceError.emptySpeakerTokenLabel(unitID: unit.id)
            }
            if case let .ambiguous(candidates) = unit.speaker, Set(candidates).count < 2 {
                throw MeetingBackendEvidenceError.invalidAmbiguity(unitID: unit.id)
            }
        }

        for (index, activity) in self.speakerActivity.enumerated() {
            guard MeetingEvidenceInterval.isValid(start: activity.start, end: activity.end) else {
                throw MeetingBackendEvidenceError.invalidActivityTiming(index: index)
            }
            guard plan.trackKindsByID[activity.token.analysisEpochID.trackID] != nil else {
                throw MeetingBackendEvidenceError.activityTokenOutOfScope(index: index)
            }
            guard activity.token.analysisEpochID.ordinal >= 0 else {
                throw MeetingBackendEvidenceError.invalidActivityEpochOrdinal(index: index)
            }
            guard activity.token.analysisEpochID.generation >= 0 else {
                throw MeetingBackendEvidenceError.invalidActivityEpochGeneration(index: index)
            }
            guard !activity.token.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MeetingBackendEvidenceError.emptyActivityTokenLabel(index: index)
            }
        }

        return self
    }

    /// Assembly scope validation: everything `validated(against:)` proves, plus proof that every
    /// epoch and span the evidence names actually exists in the validated manifest. Anything the
    /// manifest does not record is a scope violation, never a quarantinable timing defect.
    @discardableResult
    func validatedForAssembly(
        against plan: MeetingBackendPlan,
        manifest: MeetingAnalysisManifest
    ) throws -> Self {
        try self.validatedForAssembly(against: plan, spanIndex: MeetingEvidenceSpanIndex(manifest))
    }

    @discardableResult
    func validatedForAssembly(against plan: MeetingBackendPlan, spanIndex: MeetingEvidenceSpanIndex) throws -> Self {
        try self.validated(against: plan)
        for unit in self.units {
            try Task.checkCancellation()
            guard spanIndex.trackKinds[unit.trackID] != nil else {
                throw MeetingBackendEvidenceError.unknownSourceTrack(unitID: unit.id)
            }
            guard spanIndex.epochIntervals[unit.analysisEpochID] != nil else {
                throw MeetingBackendEvidenceError.unknownAnalysisEpoch(unitID: unit.id)
            }
            guard unit.analysisSpanIDs.allSatisfy({ spanIndex.spansByID[$0]?.trackID == unit.trackID }) else {
                throw MeetingBackendEvidenceError.unknownAnalysisSpan(unitID: unit.id)
            }
        }
        for (index, activity) in self.speakerActivity.enumerated() {
            try Task.checkCancellation()
            guard spanIndex.trackKinds[activity.token.analysisEpochID.trackID] != nil else {
                throw MeetingBackendEvidenceError.activityTokenOutOfScope(index: index)
            }
            guard let interval = spanIndex.epochIntervals[activity.token.analysisEpochID] else {
                throw MeetingBackendEvidenceError.activityEpochUnknown(index: index)
            }
            let tolerance = MeetingAnalysisManifestSchema.mappingToleranceSeconds
            guard activity.start >= interval.start - tolerance,
                  activity.end <= interval.end + tolerance
            else {
                throw MeetingBackendEvidenceError.activityOutsideEpoch(index: index)
            }
        }
        return self
    }
}

/// Why one input unit can never be mapped or emitted: a timing or provenance *value* defect found
/// after scope validation. These are disposition reasons, not errors — plan §4 quarantines such
/// units from normal output and forbids interval arithmetic on their bounds.
nonisolated enum MeetingUnitQuarantineReason: String, Codable, CaseIterable {
    /// Non-finite, negative or non-positive analysis-time bounds.
    case invalidTiming
    /// Confidence outside 0...1. Absent confidence is never a defect.
    case invalidConfidence
    /// The referenced spans belong to a different analysis epoch than the unit declares.
    case analysisEpochMismatch
    /// The referenced spans are not a contiguous run inside the unit's epoch, so the unit would
    /// bridge a missing or inadmissible span.
    case spansNotContiguousWithinEpoch
    /// The unit's analysis bounds are not covered by the union of the spans it references.
    case spansDoNotCoverUnitInterval
    /// The referenced spans are valid, but their transforms map the unit to non-finite,
    /// negative, or non-positive presentation bounds.
    case presentationMappingInvalid
}

/// Immutable lookup for validating many text units against the same canonical manifest.
nonisolated struct MeetingEvidenceSpanIndex {
    let trackKinds: [MeetingAudioTrackID: MeetingAudioTrackKind]
    let spansByID: [String: MeetingAnalysisSpan]
    let positionsByEpoch: [MeetingAnalysisEpochID: [String: Int]]
    let epochIntervals: [MeetingAnalysisEpochID: MeetingAnalysisInterval]

    init(_ manifest: MeetingAnalysisManifest) {
        self.trackKinds = Dictionary(manifest.tracks.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
        self.spansByID = Dictionary(manifest.allSpans.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let epochs = manifest.tracks.flatMap(\.epochs)
        self.epochIntervals = Dictionary(epochs.map { ($0.id, $0.analysisInterval) }, uniquingKeysWith: { first, _ in first })
        self.positionsByEpoch = Dictionary(epochs.map { epoch in
            let positions = Dictionary(epoch.spanIDs.enumerated().map { ($0.element, $0.offset) },
                uniquingKeysWith: { first, _ in first })
            return (epoch.id, positions)
        }, uniquingKeysWith: { first, _ in first })
    }
}

nonisolated extension MeetingFinalTextUnit {
    /// The timing/provenance quarantine classification for this unit, or `nil` when its bounds
    /// and span provenance are sound. Requires scope validation to have passed: unknown span or
    /// epoch references are errors there, never reasons here.
    func quarantineReason(in index: MeetingEvidenceSpanIndex) -> MeetingUnitQuarantineReason? {
        guard MeetingEvidenceInterval.isValid(start: self.analysisStart, end: self.analysisEnd) else {
            return .invalidTiming
        }
        if let confidence = self.confidence,
           !confidence.isFinite || confidence < 0 || confidence > 1
        {
            return .invalidConfidence
        }
        guard index.trackKinds[self.trackID] != nil else { return nil }
        let referenced = self.analysisSpanIDs.compactMap { index.spansByID[$0] }
        guard !referenced.isEmpty, referenced.count == self.analysisSpanIDs.count,
              referenced.allSatisfy({ $0.trackID == self.trackID && $0.analysisEpochID == self.analysisEpochID })
        else { return .analysisEpochMismatch }

        // The span set must be one contiguous run inside its epoch's analysis-ordered span list:
        // that is what proves the unit never bridges a missing or inadmissible span, since the
        // manifest removes exactly those from analysis time and breaks the epoch across them.
        guard let positions = index.positionsByEpoch[self.analysisEpochID],
              let firstPosition = positions[self.analysisSpanIDs[0]],
              self.analysisSpanIDs.enumerated().allSatisfy({ positions[$0.element] == firstPosition + $0.offset })
        else { return .spansNotContiguousWithinEpoch }

        let tolerance = MeetingAnalysisManifestSchema.mappingToleranceSeconds
        guard self.analysisStart >= referenced[0].analysisInterval.start - tolerance,
              self.analysisStart < referenced[0].analysisInterval.end - tolerance,
              self.analysisEnd <= referenced[referenced.count - 1].analysisInterval.end + tolerance,
              self.analysisEnd > referenced[referenced.count - 1].analysisInterval.start + tolerance
        else { return .spansDoNotCoverUnitInterval }
        let presentationStart = referenced[0].presentationMapping
            .presentationTime(forAnalysisTime: self.analysisStart)
        let presentationEnd = referenced[referenced.count - 1].presentationMapping
            .presentationTime(forAnalysisTime: self.analysisEnd)
        guard MeetingEvidenceInterval.isValid(start: presentationStart, end: presentationEnd) else {
            return .presentationMappingInvalid
        }
        return nil
    }
}
