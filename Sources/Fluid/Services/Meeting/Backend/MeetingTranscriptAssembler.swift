import CryptoKit
import Foundation

nonisolated enum MeetingSpeakerActivityCoverage {
    static func isOutside(
        _ unit: MeetingFinalTextUnit,
        activityByEpoch: [MeetingAnalysisEpochID: [MeetingBackendSpeakerActivity]],
        tolerance: TimeInterval = MeetingAnalysisManifestSchema.mappingToleranceSeconds,
        boundaryAssignments: [String: MeetingBackendSpeakerAssignment] = [:],
        preservesTokenEmissions: Bool = false
    ) -> Bool {
        if boundaryAssignments[unit.id] != nil { return false }
        // An emission marks where the decoder produced text, not the full interval in
        // which it was spoken. Nonintersection cannot classify that word as non-speech.
        // Capture/coverage/privacy admission is unchanged; contextual attribution later
        // uses the same validated recognition provenance and independent voice evidence.
        if preservesTokenEmissions, unit.precision == .word,
           unit.wordTimingProvenance?.basis == .tokenEmission,
           unit.wordTimingProvenance?.isValid == true { return false }
        guard let activity = activityByEpoch[unit.analysisEpochID], !activity.isEmpty else {
            return false
        }
        return !activity.contains {
            min($0.end, unit.analysisEnd) - max($0.start, unit.analysisStart) > tolerance
        }
    }
}

/// Word times from TDT and 80ms diarizer frames are estimates, not sample-aligned bounds.
/// Recover one adjacent boundary word, never an arbitrary run of text in silence. This shared
/// policy keeps backend attribution, assembly visibility and echo-target visibility consistent.
nonisolated enum MeetingWordBoundaryRecovery {
    private static let hop: TimeInterval = 0.08
    private static let maximumWordDuration: TimeInterval = 1.2
    private static let epsilon = MeetingAnalysisManifestSchema.mappingToleranceSeconds

    static func assignments(
        units: [MeetingFinalTextUnit],
        activityByEpoch: [MeetingAnalysisEpochID: [MeetingBackendSpeakerActivity]]
    ) -> [String: MeetingBackendSpeakerAssignment] {
        var result: [String: MeetingBackendSpeakerAssignment] = [:]
        for (epoch, epochUnits) in Dictionary(grouping: units, by: \.analysisEpochID) {
            let activity = activityByEpoch[epoch] ?? []
            guard !activity.isEmpty else { continue }
            let ordered = epochUnits.enumerated().sorted {
                ($0.element.analysisStart, $0.offset) < ($1.element.analysisStart, $1.offset)
            }.map(\.element)
            for index in ordered.indices.dropFirst() {
                let word = ordered[index]
                let previous = ordered[index - 1]
                if result[previous.id] == nil,
                   let assignment = Self.assignment(for: word, previous: previous, activity: activity)
                {
                    result[word.id] = assignment
                }
            }
        }
        return result
    }

    private static func assignment(
        for word: MeetingFinalTextUnit,
        previous: MeetingFinalTextUnit,
        activity: [MeetingBackendSpeakerActivity]
    ) -> MeetingBackendSpeakerAssignment? {
        guard word.precision == .word, previous.precision == .word,
              word.trackID == previous.trackID,
              word.analysisEpochID == previous.analysisEpochID,
              MeetingEvidenceInterval.isValid(start: word.analysisStart, end: word.analysisEnd),
              MeetingEvidenceInterval.isValid(start: previous.analysisStart, end: previous.analysisEnd),
              word.analysisEnd - word.analysisStart <= self.maximumWordDuration + self.epsilon,
              abs(word.analysisStart - previous.analysisEnd) <= self.hop + self.epsilon,
              !Set(word.analysisSpanIDs).isDisjoint(with: previous.analysisSpanIDs),
              case let .assigned(token) = previous.speaker
        else { return nil }
        switch word.speaker {
        case .unassigned: break
        case let .assigned(current) where current == token:
            // A directly supported word needs no repair and can still anchor its own ending.
            guard !activity.contains(where: {
                min($0.end, word.analysisEnd) - max($0.start, word.analysisStart) > Self.epsilon
            }) else { return nil }
        default: return nil // Never override another speaker or genuine ambiguity.
        }
        // Nemotron endpoints are Float32. One fixed microsecond is too small even at 19s;
        // allow two ULPs, bounded to 2ms, rather than extending the 80ms speech-boundary policy.
        let roundingAllowance = min(0.002, max(Self.epsilon, 2 * Double(Float(word.analysisStart).ulp)))
        let previousDuration = previous.analysisEnd - previous.analysisStart
        // The anchor itself needs substantial measured coverage. Recovered tails cannot become
        // anchors and recursively admit an ASR hallucination continuing into silence.
        let anchored = activity.contains {
            $0.token == token
                && min($0.end, previous.analysisEnd) - max($0.start, previous.analysisStart)
                >= 0.5 * previousDuration - min(roundingAllowance, 0.01 * previousDuration)
                && abs($0.end - word.analysisStart) <= Self.hop + roundingAllowance
        }
        guard anchored else { return nil }
        // Even a short competing onset vetoes inherited identity. Keep the word, but keep its
        // speaker unknown rather than pretending timing proximity proves who said it.
        let competing = activity.contains {
            $0.token != token
                && min($0.end, word.analysisEnd + Self.hop) - max($0.start, previous.analysisStart)
                > Self.epsilon
        }
        return competing ? .unassigned : .assigned(token)
    }
}

// Stage C2b1 of `MEETING_TRANSCRIPTION_IMPLEMENTATION_PLAN.md` (§4) and
// `MEETING_TRANSCRIPTION_BACKEND_ARCHITECTURE_PLAN.md` §4.6: the pure assembler every backend
// shares. It reads a frozen plan, a validated analysis manifest, final evidence, per-span
// coverage receipts and per-unit echo verdicts, and produces product speakers, transcript
// segments, the durable result sidecar, skipped chunks and product coverage gaps.
//
// It does no I/O, runs no aligner or diarizer, and applies only confirmed owner identity tokens. Every input text unit
// leaves with exactly one disposition, in the plan's precedence order: timing/provenance
// quarantine, inadmissible capture era, echo suppression, outside speaker activity,
// timing/overlap ambiguity, emitted. Every admissible manifest span must be tiled exactly once by
// receipts — a missing, duplicate, unknown or out-of-bounds receipt is a hard typed error, and
// text never implies coverage.

/// Real, per-unit cross-track echo evidence, supplied by the pipeline's existing signal/text
/// analysis. A verdict is a measured fact about one microphone unit, never a guess: in an online
/// call a microphone unit without one fails assembly.
nonisolated enum MeetingUnitEchoVerdict: Equatable {
    /// Evidence found this microphone unit is not a copy of remote (application-track) audio.
    case notEcho
    /// Evidence found this unit duplicates an application-track unit. The application copy is
    /// retained; the microphone copy is ledger-only.
    case echoSuppressed(duplicateOfUnitID: String?)
}

/// Why a presentation-time interval has no transcript coverage.
nonisolated enum MeetingAssemblyCoverageGapReason: String, Codable, CaseIterable {
    case inadmissibleCaptureEra
    case missingOrUnreadableAudio
    case processingFailed
    case skipped
    case providerTruncated
    /// An indivisible unit touched an excluded interval, so its whole text was excluded; this
    /// gap marks the unit's admissible portion as incomplete coverage (plan §4).
    case excludedUnitIncompleteCoverage
}

/// A product-visible coverage gap, in seconds elapsed since the meeting presentation origin (the
/// same meeting-relative domain used by `MeetingTranscriptSegment.start/end`).
nonisolated struct MeetingAssemblyCoverageGap: Equatable {
    let trackID: MeetingAudioTrackID
    let start: TimeInterval
    let end: TimeInterval
    let reason: MeetingAssemblyCoverageGapReason
}

/// Everything the assembler needs, already validated or frozen upstream. `plan` is the frozen
/// backend plan; the assembler re-validates the manifest against it and the evidence against both.
nonisolated struct MeetingAssemblyInput {
    let plan: MeetingBackendPlan
    let manifest: MeetingAnalysisManifest
    let evidence: MeetingFinalTranscriptEvidence
    let coverageReceipts: [MeetingSpanCoverageReceipt]
    /// Echo verdicts keyed by unit ID. Required for every online-call microphone unit that
    /// survives quarantine and admission; never consulted for in-room or application audio.
    let echoVerdicts: [String: MeetingUnitEchoVerdict]
    let confirmedLocalUserTokens: Set<MeetingBackendSpeakerToken>
    let speakerAttributionPolicy: MeetingSpeakerAttributionPolicy?

    init(
        plan: MeetingBackendPlan,
        manifest: MeetingAnalysisManifest,
        evidence: MeetingFinalTranscriptEvidence,
        coverageReceipts: [MeetingSpanCoverageReceipt],
        echoVerdicts: [String: MeetingUnitEchoVerdict] = [:],
        confirmedLocalUserTokens: Set<MeetingBackendSpeakerToken> = [],
        speakerAttributionPolicy: MeetingSpeakerAttributionPolicy? = .standard
    ) {
        self.plan = plan
        self.manifest = manifest
        self.evidence = evidence
        self.coverageReceipts = coverageReceipts
        self.echoVerdicts = echoVerdicts
        self.confirmedLocalUserTokens = confirmedLocalUserTokens
        self.speakerAttributionPolicy = speakerAttributionPolicy
    }
}

nonisolated struct MeetingAssemblyResult: Equatable {
    /// Deterministic product speakers, minted only here, scoped by attempt + track + epoch +
    /// token label. Cross-epoch identity requires explicit voice matching; tracks never merge.
    let speakers: [MeetingSessionSpeaker]
    /// Emitted and ambiguous-admitted units, once each, in presentation order. Ambiguous text is
    /// one segment retaining `.ambiguous` overlap; protected publication supplies a clearly
    /// provisional reading identity when native evidence cannot select one. Excluded units never appear.
    let segments: [MeetingTranscriptSegment]
    /// The complete disposition and coverage ledger, already passing `validated()`.
    let sidecar: MeetingResultSidecar
    /// Planned chunks at least one of whose spans the backend reported as skipped.
    let skippedChunks: [MeetingAnalysisChunkIdentity]
    let coverageGaps: [MeetingAssemblyCoverageGap]
    /// False when any gap exists, so truncation or missing work can never look like a complete
    /// transcript.
    let isComplete: Bool
}

nonisolated enum MeetingAssemblyError: LocalizedError, Equatable {
    case missingCoverageReceipt(spanID: String)
    case duplicateCoverageReceiptID(String)
    case overlappingCoverageReceipts(spanID: String)
    case unknownCoverageReceiptSpan(spanID: String)
    case coverageReceiptOutOfBounds(receiptID: String)
    case invalidCoverageReceiptInterval(receiptID: String)
    case missingEchoVerdict(unitID: String)
    case echoVerdictForUnknownUnit(unitID: String)
    case echoDuplicateTargetUnknown(unitID: String, duplicateID: String)
    case echoDuplicateTargetNotApplicationAudio(unitID: String, duplicateID: String)
    case echoDuplicateTargetNotVisible(unitID: String, duplicateID: String)
    case textContradictsCoverage(
        unitID: String,
        receiptID: String,
        status: MeetingSpanCoverageStatus
    )

    var errorDescription: String? {
        switch self {
        case let .missingCoverageReceipt(spanID):
            return "Admissible analysis span \"\(spanID)\" has no complete coverage receipt."
        case let .duplicateCoverageReceiptID(id):
            return "Coverage receipt identifier \"\(id)\" appears more than once."
        case let .overlappingCoverageReceipts(spanID):
            return "Analysis span \"\(spanID)\" has overlapping coverage receipts."
        case let .unknownCoverageReceiptSpan(spanID):
            return "A coverage receipt references unknown analysis span \"\(spanID)\"."
        case let .coverageReceiptOutOfBounds(receiptID):
            return "Coverage receipt \"\(receiptID)\" lies outside its analysis span's bounds."
        case let .invalidCoverageReceiptInterval(receiptID):
            return "Coverage receipt \"\(receiptID)\" has non-finite or non-positive bounds."
        case let .missingEchoVerdict(unitID):
            return "Online microphone text unit \"\(unitID)\" has no cross-track echo verdict."
        case let .echoVerdictForUnknownUnit(unitID):
            return "An echo verdict references unknown text unit \"\(unitID)\"."
        case let .echoDuplicateTargetUnknown(unitID, duplicateID):
            return "Echo verdict for \"\(unitID)\" names unknown duplicate target \"\(duplicateID)\"."
        case let .echoDuplicateTargetNotApplicationAudio(unitID, duplicateID):
            return "Echo verdict for \"\(unitID)\" names \"\(duplicateID)\", which is not application audio."
        case let .echoDuplicateTargetNotVisible(unitID, duplicateID):
            return "Echo verdict for \"\(unitID)\" names application unit \"\(duplicateID)\", which is not publishable."
        case let .textContradictsCoverage(unitID, receiptID, status):
            return "Text unit \"\(unitID)\" overlaps receipt \"\(receiptID)\" marked \(status.rawValue)."
        }
    }
}

nonisolated struct MeetingTranscriptAssembler {
    private let tolerance = MeetingAnalysisManifestSchema.mappingToleranceSeconds
    private let speakerNameFormat: String

    /// The product resolves this trusted UI template before assembly; assembly remains pure.
    init(speakerNameFormat: String = "Speaker %lld") {
        self.speakerNameFormat = speakerNameFormat
    }

    func assemble(_ input: MeetingAssemblyInput) throws -> MeetingAssemblyResult {
        try Task.checkCancellation()
        let manifest = try input.manifest.validated(against: input.plan)
        let spanIndex = MeetingEvidenceSpanIndex(manifest)
        let evidence = try input.evidence.validatedForAssembly(against: input.plan, spanIndex: spanIndex)
        let unitIDs = Set(evidence.units.map(\.id))
        let unitsByID = Dictionary(
            evidence.units.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for unitID in input.echoVerdicts.keys where !unitIDs.contains(unitID) {
            throw MeetingAssemblyError.echoVerdictForUnknownUnit(unitID: unitID)
        }

        let receipts = try self.reconcileCoverage(manifest: manifest, receipts: input.coverageReceipts)
        let spansByID = spanIndex.spansByID
        let receiptsBySpanID = Dictionary(grouping: receipts, by: \.spanID)
        let activityByEpoch = Dictionary(grouping: evidence.speakerActivity) { $0.token.analysisEpochID }
        let boundaryAssignments = MeetingWordBoundaryRecovery.assignments(
            units: evidence.units.filter { $0.quarantineReason(in: spanIndex) == nil },
            activityByEpoch: activityByEpoch
        )
        let inadmissibleGapsByTrack = Dictionary(grouping: manifest.allGaps.filter {
            $0.reason == .inadmissibleCaptureEra && $0.recordedInterval != nil
        }) { $0.trackID }

        var dispositions: [MeetingTextUnitDispositionRecord] = []
        var emitted: [(unit: MeetingFinalTextUnit, presentation: MeetingAnalysisInterval)] = []
        var remainderGaps: [MeetingAssemblyCoverageGap] = []
        var excludedPresentationBarriers: [MeetingAudioTrackID: [MeetingSpeakerAttributionInterval]] = [:]
        var unsafeProvisionalEpochs = Set<MeetingAnalysisEpochID>()

        let canonicalUnits = evidence.units.sorted { $0.id < $1.id }
        for unit in canonicalUnits {
            try Task.checkCancellation()
            if let quarantine = unit.quarantineReason(in: spanIndex) {
                // No interval arithmetic on quarantined bounds (plan §4).
                unsafeProvisionalEpochs.insert(unit.analysisEpochID)
                for spanID in unit.analysisSpanIDs {
                    if let span = spansByID[spanID] { unsafeProvisionalEpochs.insert(span.analysisEpochID) }
                }
                dispositions.append(MeetingTextUnitDispositionRecord(
                    unitID: unit.id,
                    disposition: .rejectedInvalidTiming,
                    reasonCode: quarantine.rawValue
                ))
                continue
            }
            let spans = unit.analysisSpanIDs.compactMap { spansByID[$0] }
            let presentation = MeetingAnalysisInterval(
                start: spans[0].presentationMapping.presentationTime(forAnalysisTime: unit.analysisStart),
                end: spans[spans.count - 1].presentationMapping
                    .presentationTime(forAnalysisTime: unit.analysisEnd)
            )
            let recorded = MeetingAnalysisInterval(
                start: spans[0].recordedInterval.start
                    + (unit.analysisStart - spans[0].analysisInterval.start),
                end: spans[spans.count - 1].recordedInterval.start
                    + (unit.analysisEnd - spans[spans.count - 1].analysisInterval.start)
            )
            try self.validateCoverageStatus(
                for: unit,
                spans: spans,
                receiptsBySpanID: receiptsBySpanID
            )

            if self.intersectsInadmissibleGap(
                recorded, gaps: inadmissibleGapsByTrack[unit.trackID] ?? []
            ) {
                dispositions.append(MeetingTextUnitDispositionRecord(
                    unitID: unit.id,
                    disposition: .inadmissible,
                    reasonCode: MeetingUnitDispositionReason.inadmissibleCaptureEra.rawValue
                ))
                remainderGaps.append(contentsOf: self.admissibleRemainderGaps(
                    of: recorded,
                    excluding: inadmissibleGapsByTrack[unit.trackID] ?? [],
                    trackID: unit.trackID
                ))
                excludedPresentationBarriers[unit.trackID, default: []].append(.init(
                    start: presentation.start, end: presentation.end
                ))
                continue
            }

            if manifest.captureMode.capturesComputerAudio,
               manifest.track(unit.trackID)?.kind == .microphone
            {
                guard let verdict = input.echoVerdicts[unit.id] else {
                    throw MeetingAssemblyError.missingEchoVerdict(unitID: unit.id)
                }
                if case let .echoSuppressed(duplicateOfUnitID) = verdict {
                    if let duplicateOfUnitID {
                        guard let duplicate = unitsByID[duplicateOfUnitID] else {
                            throw MeetingAssemblyError.echoDuplicateTargetUnknown(
                                unitID: unit.id,
                                duplicateID: duplicateOfUnitID
                            )
                        }
                        guard manifest.track(duplicate.trackID)?.kind == .applicationAudio else {
                            throw MeetingAssemblyError.echoDuplicateTargetNotApplicationAudio(
                                unitID: unit.id,
                                duplicateID: duplicateOfUnitID
                            )
                        }
                        guard duplicate.quarantineReason(in: spanIndex) == nil,
                              !MeetingSpeakerActivityCoverage.isOutside(
                                  duplicate,
                                  activityByEpoch: activityByEpoch,
                                  boundaryAssignments: boundaryAssignments,
                                  preservesTokenEmissions: input.speakerAttributionPolicy?.enableTokenEmissionContext == true
                              )
                        else {
                            throw MeetingAssemblyError.echoDuplicateTargetNotVisible(
                                unitID: unit.id,
                                duplicateID: duplicateOfUnitID
                            )
                        }
                    }
                    dispositions.append(MeetingTextUnitDispositionRecord(
                        unitID: unit.id,
                        disposition: .echoSuppressed,
                        reasonCode: MeetingUnitDispositionReason.crossTrackEcho.rawValue
                    ))
                    excludedPresentationBarriers[unit.trackID, default: []].append(.init(
                        start: presentation.start, end: presentation.end
                    ))
                    continue
                }
            }

            if MeetingSpeakerActivityCoverage.isOutside(
                unit, activityByEpoch: activityByEpoch, boundaryAssignments: boundaryAssignments,
                preservesTokenEmissions: input.speakerAttributionPolicy?.enableTokenEmissionContext == true
            ) {
                dispositions.append(MeetingTextUnitDispositionRecord(
                    unitID: unit.id,
                    disposition: .outsideActivity,
                    reasonCode: MeetingUnitDispositionReason.outsideSpeakerActivity.rawValue
                ))
                excludedPresentationBarriers[unit.trackID, default: []].append(.init(
                    start: presentation.start, end: presentation.end
                ))
                continue
            }

            if case .ambiguous = unit.speaker {
                dispositions.append(MeetingTextUnitDispositionRecord(
                    unitID: unit.id,
                    disposition: .ambiguousUnassigned,
                    reasonCode: MeetingUnitDispositionReason.ambiguousSpeaker.rawValue
                ))
                emitted.append((unit, presentation))
            } else if spans.contains(where: { $0.timing.certainty == .timingUncertain }) {
                dispositions.append(MeetingTextUnitDispositionRecord(
                    unitID: unit.id,
                    disposition: .ambiguousUnassigned,
                    reasonCode: MeetingUnitDispositionReason.timingUncertain.rawValue
                ))
                emitted.append((unit, presentation))
            } else {
                dispositions.append(MeetingTextUnitDispositionRecord(
                    unitID: unit.id,
                    disposition: .emitted
                ))
                emitted.append((unit, presentation))
            }
        }

        let dispositionByUnitID = Dictionary(
            dispositions.map { ($0.unitID, $0.disposition) },
            uniquingKeysWith: { first, _ in first }
        )
        let dispositionReasonByUnitID = Dictionary(
            dispositions.map { ($0.unitID, $0.reasonCode) },
            uniquingKeysWith: { first, _ in first }
        )
        // Resolve presentation only after admission and quarantine. Excluded text is a
        // context barrier, and an unplaceable unit disables contextual guesses in its epoch.
        let attributionDecisions = try Self.attributionDecisions(
            units: evidence.units, activity: evidence.speakerActivity,
            policy: input.speakerAttributionPolicy, dispositions: dispositions,
            coverageReceipts: receipts, manifest: manifest
        )
        let decisionsByID = Dictionary(uniqueKeysWithValues: attributionDecisions.map { ($0.unitID, $0) })
        // Ambiguous-admitted units produce a segment but mint no speaker: their candidates are
        // reported, never resolved into a product identity.
        let visibleUnits = emitted.filter { dispositionByUnitID[$0.unit.id] == .emitted }
        let visibleTokens = Set(visibleUnits.compactMap { item -> MeetingBackendSpeakerToken? in
            guard case let .assigned(token) = item.unit.speaker else { return nil }
            return token
        })
        let identityLinks = evidence.speakerSlotsContinueAcrossEpochs
            ? MeetingSpeakerVoiceMatcher.continuityLinks(allowedTokens: visibleTokens)
            : MeetingSpeakerVoiceMatcher.links(profiles: evidence.voiceProfiles, allowedTokens: visibleTokens)
        let speakers = self.makeSpeakers(
            attemptID: manifest.attemptID,
            trackKinds: Dictionary(uniqueKeysWithValues: manifest.tracks.map { ($0.id, $0.kind) }),
            emitted: visibleUnits,
            identityLinks: identityLinks,
            confirmedLocalUserTokens: input.confirmedLocalUserTokens,
            activity: evidence.speakerActivity,
            useVoicedAdmission: input.speakerAttributionPolicy?.enableVoicedSpeakerAdmission == true,
            useProvisionalIdentities: input.speakerAttributionPolicy?.enableProvisionalSpeakerIdentities == true,
            useStableSpeakerOpening: input.speakerAttributionPolicy?.enableStableSpeakerOpening == true
        )
        let speakerIDsByToken = Dictionary(
            speakers.map { ($0.token, $0.speaker.id) },
            uniquingKeysWith: { first, _ in first }
        )
        // Word timestamps may tie. Preserve the backend's original word order, not the
        // lexical unit ID order used for sidecars or the attempt-dependent segment UUID.
        let sourceOffsets = Dictionary(uniqueKeysWithValues: evidence.units.enumerated().map { ($0.element.id, $0.offset) })
        let segments = emitted
            .map { unit, presentation -> (offset: Int, segment: MeetingTranscriptSegment) in
                let disposition = dispositionByUnitID[unit.id]
                let reasonCode = dispositionReasonByUnitID[unit.id] ?? nil
                let isSpeakerAmbiguous = disposition == .ambiguousUnassigned
                    && reasonCode == MeetingUnitDispositionReason.ambiguousSpeaker.rawValue
                let isTimingUncertain = unit.analysisSpanIDs.contains {
                    spansByID[$0]?.timing.certainty == .timingUncertain
                }
                let decision = decisionsByID[unit.id]
                let hasSeveralSpeakers = isSpeakerAmbiguous || decision.map {
                    [.simultaneous, .consecutive, .conflict].contains($0.relation)
                } == true
                let speakerID: SessionSpeakerID? = {
                    if let decision = decisionsByID[unit.id] {
                        return decision.selectedToken.flatMap { speakerIDsByToken[$0] }
                    }
                    guard disposition == .emitted, case let .assigned(token) = unit.speaker else { return nil }
                    return speakerIDsByToken[token]
                }()
                let attributionState: MeetingTranscriptAttributionState = {
                    if isTimingUncertain { return .timingUncertain }
                    if speakerID != nil { return .assigned }
                    if hasSeveralSpeakers { return .overlappingSpeakers }
                    return .unassigned
                }()
                let segment = MeetingTranscriptSegment(
                    id: Self.stableUUID("segment:\(manifest.attemptID.uuidString):\(unit.id)"),
                    start: Self.mediaTime(presentation.start),
                    end: Self.mediaTime(max(presentation.start, presentation.end)),
                    sourceTrackID: unit.trackID,
                    speakerID: speakerID,
                    text: unit.text,
                    revision: 0,
                    status: .final,
                    overlap: hasSeveralSpeakers ? .ambiguous : .none,
                    completeness: .complete,
                    isLikelyEcho: nil,
                    attributionState: attributionState,
                    nativePrecision: unit.precision,
                    nativeUnitID: unit.id,
                    nativeSpeakerAssignment: unit.speaker,
                    nativeTiming: .init(start: presentation.start, end: presentation.end),
                    nativeWordTimingProvenance: unit.wordTimingProvenance,
                    speakerAttribution: decisionsByID[unit.id].flatMap {
                        MeetingTranscriptSpeakerAttribution.readingSummary(decision: $0, speakerIDs: speakerIDsByToken)
                    },
                    speakerIdentityIsProvisional: speakerID.flatMap { id in
                        speakers.first { $0.speaker.id == id }?.speaker.identityIsProvisional == true ? true : nil
                    }
                )
                return (sourceOffsets[unit.id] ?? 0, segment)
            }
            .sorted {
                ($0.segment.start, $0.segment.end, $0.segment.sourceTrackID.uuidString, $0.offset)
                    < ($1.segment.start, $1.segment.end, $1.segment.sourceTrackID.uuidString, $1.offset)
            }
            .map(\.segment)

        let receiptGaps = self.receiptCoverageGaps(
            manifest: manifest, spansByID: spansByID, receipts: receipts
        )
        let manifestGaps = self.manifestCoverageGaps(manifest: manifest)
        let coverageGaps = (receiptGaps + manifestGaps + remainderGaps).sorted {
            ($0.trackID.uuidString, $0.start, $0.end, $0.reason.rawValue)
                < ($1.trackID.uuidString, $1.start, $1.end, $1.reason.rawValue)
        }
        let skippedChunks = self.skippedChunks(spansByID: spansByID, receipts: receipts)

        let sidecar = try MeetingResultSidecar(
            backendID: evidence.backendID,
            backendVersion: input.plan.backendVersion,
            attemptID: evidence.attemptID,
            analysisManifest: manifest,
            units: canonicalUnits,
            dispositions: dispositions,
            coverageReceipts: receipts,
            speakerIdentityLinks: identityLinks,
            speakerActivity: evidence.speakerActivity,
            speakerAttributionPolicy: input.speakerAttributionPolicy,
            speakerAttributionDecisions: attributionDecisions
        ).validated()

        let hasQuarantinedUnit = dispositions.contains {
            $0.disposition == .rejectedInvalidTiming
        }
        var seenSpeakerIDs = Set<SessionSpeakerID>()
        var publicationBarriers = excludedPresentationBarriers
        for gap in coverageGaps {
            publicationBarriers[gap.trackID, default: []].append(.init(start: gap.start, end: gap.end))
        }
        let product = try MeetingStreamingProtectedWordTail.finalizingProtectedTranscript(
            .init(segments: segments, speakers: speakers.map(\.speaker).filter { seenSpeakerIDs.insert($0.id).inserted }),
            attemptID: manifest.attemptID, policy: input.speakerAttributionPolicy, speakerNameFormat: self.speakerNameFormat,
            trackKinds: Dictionary(uniqueKeysWithValues: manifest.tracks.map { ($0.id, $0.kind) }),
            barriersByTrack: publicationBarriers, contextualBarrierEpochIDs: unsafeProvisionalEpochs,
            epochForSegment: { segment in
                segment.nativeUnitID.flatMap { unitsByID[$0]?.analysisEpochID }
            }
        )
        return MeetingAssemblyResult(
            speakers: product.speakers,
            segments: product.segments,
            sidecar: sidecar,
            skippedChunks: skippedChunks,
            coverageGaps: coverageGaps,
            isComplete: coverageGaps.isEmpty
                && manifest.allGaps.isEmpty
                && !hasQuarantinedUnit
        )
    }

    static func attributionDecisions(
        units: [MeetingFinalTextUnit], activity: [MeetingBackendSpeakerActivity],
        policy: MeetingSpeakerAttributionPolicy?, dispositions: [MeetingTextUnitDispositionRecord],
        coverageReceipts: [MeetingSpanCoverageReceipt], manifest: MeetingAnalysisManifest
    ) throws -> [MeetingSpeakerAttributionDecision] {
        guard let policy else { return [] }
        let records = Dictionary(uniqueKeysWithValues: dispositions.map { ($0.unitID, $0) })
        let spans = Dictionary(manifest.allSpans.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let usable = units.filter { unit in
            // Quarantine means the declared timeline cannot be trusted, even when its
            // numeric bounds happen to be finite. Do not query acoustic intervals for it.
            guard records[unit.id]?.disposition != .rejectedInvalidTiming else { return false }
            return MeetingEvidenceInterval.isValid(start: unit.analysisStart, end: unit.analysisEnd)
                && (unit.confidence.map { $0.isFinite && $0 >= 0 && $0 <= 1 } ?? true)
        }
        let usableIDs = Set(usable.map(\.id))
        let unsafeEpochs = Set(units.filter { !usableIDs.contains($0.id) }.flatMap { unit in
            [unit.analysisEpochID] + unit.analysisSpanIDs.compactMap { spans[$0]?.analysisEpochID }
        })
        var contextualBarriers: [MeetingSpeakerAttributionContextBarrier] = []
        for receipt in coverageReceipts where receipt.status != .processed {
            guard let span = spans[receipt.spanID] else {
                throw MeetingAssemblyError.unknownCoverageReceiptSpan(spanID: receipt.spanID)
            }
            contextualBarriers.append(.init(
                analysisEpochID: span.analysisEpochID,
                interval: .init(start: receipt.analysisStart, end: receipt.analysisEnd)
            ))
        }
        for span in manifest.allSpans where span.timing.certainty == .timingUncertain {
            contextualBarriers.append(.init(
                analysisEpochID: span.analysisEpochID,
                interval: .init(start: span.analysisInterval.start, end: span.analysisInterval.end)
            ))
        }
        // Manifest gaps are in recorded time and have no analysis samples. Their validated
        // epoch resets already separate context; never reinterpret recorded bounds as analysis.
        let barriers = Set(usable.filter { unit in
            guard let record = records[unit.id] else { return true }
            let publishable = record.disposition == .emitted || record.disposition == .ambiguousUnassigned
            return !publishable || unit.analysisSpanIDs.contains { spans[$0]?.timing.certainty == .timingUncertain }
        }.map(\.id))
        return try MeetingSpeakerAttribution.resolve(
            units: usable,
            activity: activity,
            policy: policy,
            barrierUnitIDs: barriers,
            contextualBarrierEpochIDs: unsafeEpochs,
            contextualBarriers: contextualBarriers
        )
    }

    // MARK: - Coverage reconciliation

    private func validateCoverageStatus(
        for unit: MeetingFinalTextUnit,
        spans: [MeetingAnalysisSpan],
        receiptsBySpanID: [String: [MeetingSpanCoverageReceipt]]
    ) throws {
        for span in spans {
            let coveredStart = max(unit.analysisStart, span.analysisInterval.start)
            let coveredEnd = min(unit.analysisEnd, span.analysisInterval.end)
            guard coveredEnd - coveredStart > self.tolerance else { continue }
            let overlappingReceipts = (receiptsBySpanID[span.id] ?? []).filter {
                min($0.analysisEnd, coveredEnd) - max($0.analysisStart, coveredStart)
                    > self.tolerance
            }
            if let contradiction = overlappingReceipts.first(where: { $0.status != .processed }) {
                throw MeetingAssemblyError.textContradictsCoverage(
                    unitID: unit.id,
                    receiptID: contradiction.id,
                    status: contradiction.status
                )
            }
        }
    }

    /// Receipts must tile every admissible span's analysis interval exactly once. The manifest's
    /// own gaps need no receipt — the backend never saw that audio — and a span full of recognized
    /// text but no receipt fails here: text never implies coverage.
    private func reconcileCoverage(
        manifest: MeetingAnalysisManifest,
        receipts: [MeetingSpanCoverageReceipt]
    ) throws -> [MeetingSpanCoverageReceipt] {
        var seenIDs = Set<String>()
        for receipt in receipts {
            try Task.checkCancellation()
            guard seenIDs.insert(receipt.id).inserted else {
                throw MeetingAssemblyError.duplicateCoverageReceiptID(receipt.id)
            }
        }
        let spansByID = Dictionary(
            manifest.allSpans.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var receiptsBySpan: [String: [MeetingSpanCoverageReceipt]] = [:]
        for receipt in receipts {
            guard MeetingEvidenceInterval.isValid(start: receipt.analysisStart, end: receipt.analysisEnd) else {
                throw MeetingAssemblyError.invalidCoverageReceiptInterval(receiptID: receipt.id)
            }
            guard let span = spansByID[receipt.spanID] else {
                throw MeetingAssemblyError.unknownCoverageReceiptSpan(spanID: receipt.spanID)
            }
            guard span.analysisInterval.start - self.tolerance <= receipt.analysisStart,
                  receipt.analysisEnd <= span.analysisInterval.end + self.tolerance
            else {
                throw MeetingAssemblyError.coverageReceiptOutOfBounds(receiptID: receipt.id)
            }
            receiptsBySpan[receipt.spanID, default: []].append(receipt)
        }
        for span in manifest.allSpans {
            try Task.checkCancellation()
            guard let spanReceipts = receiptsBySpan[span.id] else {
                throw MeetingAssemblyError.missingCoverageReceipt(spanID: span.id)
            }
            var cursor = span.analysisInterval.start
            for receipt in spanReceipts.sorted(by: { $0.analysisStart < $1.analysisStart }) {
                if receipt.analysisStart < cursor - self.tolerance {
                    throw MeetingAssemblyError.overlappingCoverageReceipts(spanID: span.id)
                }
                guard receipt.analysisStart <= cursor + self.tolerance else {
                    throw MeetingAssemblyError.missingCoverageReceipt(spanID: span.id)
                }
                cursor = max(cursor, receipt.analysisEnd)
            }
            guard cursor >= span.analysisInterval.end - self.tolerance else {
                throw MeetingAssemblyError.missingCoverageReceipt(spanID: span.id)
            }
        }
        return receipts.sorted {
            ($0.spanID, $0.analysisStart, $0.analysisEnd, $0.status.rawValue, $0.id)
                < ($1.spanID, $1.analysisStart, $1.analysisEnd, $1.status.rawValue, $1.id)
        }
    }

    // MARK: - Admission

    private func intersectsInadmissibleGap(
        _ presentation: MeetingAnalysisInterval,
        gaps: [MeetingAnalysisGap]
    ) -> Bool {
        gaps.contains { gap in
            guard let recorded = gap.recordedInterval else { return false }
            return min(recorded.end, presentation.end) - max(recorded.start, presentation.start)
                > self.tolerance
        }
    }

    /// The admissible portion of a whole-unit exclusion, recorded as incomplete coverage.
    private func admissibleRemainderGaps(
        of presentation: MeetingAnalysisInterval,
        excluding gaps: [MeetingAnalysisGap],
        trackID: MeetingAudioTrackID
    ) -> [MeetingAssemblyCoverageGap] {
        let excluded = gaps.compactMap(\.recordedInterval)
            .filter {
                min($0.end, presentation.end) - max($0.start, presentation.start) > self.tolerance
            }
            .sorted { $0.start < $1.start }
        var pieces: [MeetingAnalysisInterval] = [presentation]
        for interval in excluded {
            pieces = pieces.flatMap { piece -> [MeetingAnalysisInterval] in
                let overlapStart = max(piece.start, interval.start)
                let overlapEnd = min(piece.end, interval.end)
                guard overlapEnd - overlapStart > self.tolerance else { return [piece] }
                var remainder: [MeetingAnalysisInterval] = []
                if overlapStart - piece.start > self.tolerance {
                    remainder.append(MeetingAnalysisInterval(start: piece.start, end: overlapStart))
                }
                if piece.end - overlapEnd > self.tolerance {
                    remainder.append(MeetingAnalysisInterval(start: overlapEnd, end: piece.end))
                }
                return remainder
            }
        }
        return pieces.map {
            MeetingAssemblyCoverageGap(
                trackID: trackID,
                start: $0.start,
                end: $0.end,
                reason: .excludedUnitIncompleteCoverage
            )
        }
    }

    // MARK: - Gaps and skipped chunks

    private func receiptCoverageGaps(
        manifest: MeetingAnalysisManifest,
        spansByID: [String: MeetingAnalysisSpan],
        receipts: [MeetingSpanCoverageReceipt]
    ) -> [MeetingAssemblyCoverageGap] {
        receipts.compactMap { receipt in
            let reason: MeetingAssemblyCoverageGapReason
            switch receipt.status {
            case .processed: return nil
            case .failed: reason = .processingFailed
            case .skipped: reason = .skipped
            case .providerTruncated: reason = .providerTruncated
            }
            guard let span = spansByID[receipt.spanID] else { return nil }
            let transform = span.presentationMapping
            return MeetingAssemblyCoverageGap(
                trackID: span.trackID,
                start: transform.presentationTime(forAnalysisTime: receipt.analysisStart),
                end: transform.presentationTime(forAnalysisTime: receipt.analysisEnd),
                reason: reason
            )
        }
    }

    /// Manifest gaps are facts the builder established; presentation uses the recorded interval
    /// directly because an unreadable or inadmissible piece has no de-drift correction to apply.
    private func manifestCoverageGaps(
        manifest: MeetingAnalysisManifest
    ) -> [MeetingAssemblyCoverageGap] {
        manifest.allGaps.compactMap { gap in
            guard let recorded = gap.recordedInterval else { return nil }
            return MeetingAssemblyCoverageGap(
                trackID: gap.trackID,
                start: recorded.start,
                end: recorded.end,
                reason: gap.reason == .inadmissibleCaptureEra
                    ? .inadmissibleCaptureEra
                    : .missingOrUnreadableAudio
            )
        }
    }

    private func skippedChunks(
        spansByID: [String: MeetingAnalysisSpan],
        receipts: [MeetingSpanCoverageReceipt]
    ) -> [MeetingAnalysisChunkIdentity] {
        var seen = Set<MeetingAnalysisChunkIdentity>()
        var skipped: [MeetingAnalysisChunkIdentity] = []
        for receipt in receipts where receipt.status == .skipped {
            guard let span = spansByID[receipt.spanID], seen.insert(span.chunk).inserted else { continue }
            skipped.append(span.chunk)
        }
        return skipped.sorted {
            ($0.trackID.uuidString, $0.sequence, $0.chunkID.uuidString)
                < ($1.trackID.uuidString, $1.sequence, $1.chunkID.uuidString)
        }
    }

    // MARK: - Product speakers and segments

    /// Beside a substantial speaker on its track, a speaker needs this much evidence, across all
    /// its linked epochs, to get a name.
    static let minimumSpeakerWords = 10
    static let minimumSpeakerSeconds: TimeInterval = 5

    /// Only the assembler mints product speaker IDs. The key is attempt + track + epoch + token
    /// label. Cross-epoch identity requires explicit links: voice evidence, or a diarizer that kept
    /// one state per track. Recomputed attempts never inherit an old identity. You is never
    /// inferred here; only externally verified owner tokens can receive that label.
    private func makeSpeakers(
        attemptID: UUID,
        trackKinds: [MeetingAudioTrackID: MeetingAudioTrackKind],
        emitted: [(unit: MeetingFinalTextUnit, presentation: MeetingAnalysisInterval)],
        identityLinks: [MeetingSpeakerIdentityLink],
        priorSpeakers: [MeetingSessionSpeaker] = [],
        confirmedLocalUserTokens: Set<MeetingBackendSpeakerToken> = [],
        activity: [MeetingBackendSpeakerActivity] = [],
        useVoicedAdmission: Bool = false,
        useProvisionalIdentities: Bool = false,
        useStableSpeakerOpening: Bool = false,
        contextualBarriers: [MeetingSpeakerAttributionContextBarrier] = [],
        voicedAdmissionUnitIDs: Set<String>? = nil,
        qualifiedNativeTokens: Set<MeetingBackendSpeakerToken> = []
    ) -> [(token: MeetingBackendSpeakerToken, speaker: MeetingSessionSpeaker)] {
        var tokens: [MeetingBackendSpeakerToken] = []
        var seen = Set<MeetingBackendSpeakerToken>()
        for (unit, _) in emitted {
            if useStableSpeakerOpening, !MeetingTranscriptSegment.textContainsLexicalContent(unit.text) { continue }
            guard case let .assigned(token) = unit.speaker, seen.insert(token).inserted else { continue }
            tokens.append(token)
        }
        for token in qualifiedNativeTokens where seen.insert(token).inserted {
            tokens.append(token)
        }
        tokens.sort {
            ($0.analysisEpochID.trackID.uuidString, $0.analysisEpochID.ordinal, $0.analysisEpochID.generation, $0.label)
                < ($1.analysisEpochID.trackID.uuidString, $1.analysisEpochID.ordinal, $1.analysisEpochID.generation, $1.label)
        }
        let canonicalByToken = Dictionary(uniqueKeysWithValues: identityLinks.map { ($0.token, $0.canonicalToken) })
        // A slot heard for a word or two (a cough, crosstalk) next to real speakers on the same
        // track is not a person. Its lines stay in the transcript without a speaker instead of
        // minting "Speaker N". A track where every slot is brief keeps them all.
        var wordsByIdentity: [MeetingBackendSpeakerToken: Int] = [:]
        var unitIntervals: [MeetingBackendSpeakerToken: [MeetingAnalysisInterval]] = [:]
        var voicedUnitIntervals: [MeetingBackendSpeakerToken: [MeetingAnalysisInterval]] = [:]
        for (unit, _) in emitted {
            if useStableSpeakerOpening, !MeetingTranscriptSegment.textContainsLexicalContent(unit.text) { continue }
            guard case let .assigned(token) = unit.speaker else { continue }
            if useVoicedAdmission {
                guard useStableSpeakerOpening ? MeetingTranscriptSegment.textContainsLexicalContent(unit.text)
                    : unit.text.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { continue }
                if voicedAdmissionUnitIDs?.contains(unit.id) != false,
                   !contextualBarriers.contains(where: { $0.analysisEpochID == unit.analysisEpochID
                           && min($0.interval.end, unit.analysisEnd) - max($0.interval.start, unit.analysisStart)
                           > MeetingAnalysisManifestSchema.mappingToleranceSeconds
                   })
                {
                    voicedUnitIntervals[token, default: []].append(.init(start: unit.analysisStart, end: unit.analysisEnd))
                }
            }
            let identity = canonicalByToken[token] ?? token
            wordsByIdentity[identity, default: 0] += unit.text.split(whereSeparator: \.isWhitespace).count
            unitIntervals[token, default: []].append(.init(start: unit.analysisStart, end: unit.analysisEnd))
        }
        let activityByToken = Dictionary(grouping: activity, by: \.token)
        var secondsByIdentity: [MeetingBackendSpeakerToken: TimeInterval] = [:]
        for (token, intervals) in unitIntervals {
            let identity = canonicalByToken[token] ?? token
            if activity.isEmpty {
                secondsByIdentity[identity, default: 0] += Self.unionIntervals(intervals).reduce(0) { $0 + $1.duration }
            } else {
                let voice = Self.unionIntervals((activityByToken[token] ?? []).map {
                    MeetingAnalysisInterval(start: $0.start, end: $0.end)
                })
                if useVoicedAdmission {
                    // CTC emits lexical spikes, not an acoustic occupancy mask. Count the
                    // actual voiced bouts containing independent lexical evidence instead.
                    let supported = voice.filter { bout in (voicedUnitIntervals[token] ?? []).contains {
                        min($0.end, bout.end) - max($0.start, bout.start) > MeetingAnalysisManifestSchema.mappingToleranceSeconds
                    } }
                    // Unsafe/manual source rows retain the former envelope admission, but
                    // cannot expand forty milliseconds into a whole native voiced bout.
                    secondsByIdentity[identity, default: 0] += max(
                        Self.intersectionDuration(intervals, voice),
                        supported.reduce(0) { $0 + $1.duration }
                    )
                } else {
                    secondsByIdentity[identity, default: 0] += Self.intersectionDuration(intervals, voice)
                }
            }
        }
        let isSubstantial = { (identity: MeetingBackendSpeakerToken) in
            // A heuristic owning many ASR words cannot manufacture voice duration.
            (activity.isEmpty && wordsByIdentity[identity, default: 0] >= Self.minimumSpeakerWords)
                || secondsByIdentity[identity, default: 0] >= Self.minimumSpeakerSeconds
        }
        let tracksWithSubstantialSpeaker = Set(wordsByIdentity.keys.filter(isSubstantial).map(\.analysisEpochID.trackID))
        // A first real lexical voice may be shown immediately. Once a track has an actual
        // identity, an extra native slot must earn its own voiced qualification instead of
        // consuming a product number for every brief or unstable bout.
        let tracksWithPriorSpeaker = Set(trackKinds.keys.filter { trackID in
            priorSpeakers.contains { $0.mergedIntoSpeakerID == nil
                && $0.diarizationClusterID?.hasPrefix("\(trackID.uuidString)#") == true
            }
        })
        var firstTokenByTrack: [MeetingAudioTrackID: MeetingBackendSpeakerToken] = [:]
        if useStableSpeakerOpening {
            for (unit, _) in emitted {
                guard MeetingTranscriptSegment.textContainsLexicalContent(unit.text),
                      case let .assigned(token) = unit.speaker,
                      firstTokenByTrack[unit.trackID] == nil else { continue }
                firstTokenByTrack[unit.trackID] = token
            }
        }
        let speakingTokens = tokens.filter { token in
            let identity = canonicalByToken[token] ?? token
            if useStableSpeakerOpening {
                let id = Self.speakerID(attemptID: attemptID, token: identity)
                let existing = priorSpeakers.contains { $0.id == id && $0.mergedIntoSpeakerID == nil }
                // An explicit cross-epoch link continues the first admitted identity. Comparing
                // raw epoch-scoped tokens would discard its later words as an extra participant.
                let sharesFirstIdentity = firstTokenByTrack[token.analysisEpochID.trackID].map {
                    (canonicalByToken[$0] ?? $0) == identity
                } == true
                return existing || qualifiedNativeTokens.contains(token) || isSubstantial(identity)
                    || confirmedLocalUserTokens.contains(token)
                    || (
                        !tracksWithPriorSpeaker.contains(token.analysisEpochID.trackID)
                            && sharesFirstIdentity
                    )
            }
            return useProvisionalIdentities || qualifiedNativeTokens.contains(token) || isSubstantial(identity)
                || !tracksWithSubstantialSpeaker.contains(identity.analysisEpochID.trackID)
        }
        let localIdentities = Set(confirmedLocalUserTokens.map { canonicalByToken[$0] ?? $0 })
        let mapped: [(token: MeetingBackendSpeakerToken, speaker: MeetingSessionSpeaker)] = speakingTokens.map { token in
            let canonical = canonicalByToken[token] ?? token
            let scopedClusterID = Self.scopedClusterID(for: canonical)
            let speakerID = Self.speakerID(attemptID: attemptID, token: canonical)
            let isLocalUser = localIdentities.contains(canonical)
            let qualified = qualifiedNativeTokens.contains(token) || isSubstantial(canonical) || isLocalUser
            if var prior = priorSpeakers.first(where: { $0.id == speakerID }) {
                prior.isLocalUser = isLocalUser
                if qualified, useProvisionalIdentities || prior.identityIsProvisional != nil {
                    prior.identityIsProvisional = false
                }
                return (token, prior)
            }
            return (
                token,
                MeetingSessionSpeaker(
                    id: speakerID,
                    displayName: String(format: self.speakerNameFormat, Int64(1)),
                    diarizationClusterID: scopedClusterID,
                    trackKind: trackKinds[token.analysisEpochID.trackID] ?? .microphone,
                    isLocalUser: isLocalUser,
                    identityCandidates: [],
                    generatedParticipantNumber: isLocalUser ? 0 : 1,
                    identityIsProvisional: useProvisionalIdentities ? !qualified : nil
                )
            )
        }
        var ordered = priorSpeakers
        var indices = Dictionary(ordered.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        for item in mapped {
            if let index = indices[item.speaker.id] { ordered[index] = item.speaker }
            else { indices[item.speaker.id] = ordered.count; ordered.append(item.speaker) }
        }
        let numbered = MeetingSessionSpeaker.numberingGeneratedParticipants(ordered, speakerNameFormat: self.speakerNameFormat)
        return mapped.map { ($0.token, numbered[indices[$0.speaker.id]!]) }
    }

    private static func unionIntervals(_ intervals: [MeetingAnalysisInterval]) -> [MeetingAnalysisInterval] {
        var result: [MeetingAnalysisInterval] = []
        for item in intervals.sorted(by: { ($0.start, $0.end) < ($1.start, $1.end) }) {
            if let previous = result.last, item.start <= previous.end {
                result[result.count - 1] = .init(start: previous.start, end: max(previous.end, item.end))
            } else { result.append(item) }
        }
        return result
    }

    private static func intersectionDuration(_ first: [MeetingAnalysisInterval], _ second: [MeetingAnalysisInterval]) -> TimeInterval {
        let lhs = Self.unionIntervals(first), rhs = Self.unionIntervals(second)
        var i = 0, j = 0
        var duration: TimeInterval = 0
        while i < lhs.count, j < rhs.count {
            duration += max(0, min(lhs[i].end, rhs[j].end) - max(lhs[i].start, rhs[j].start))
            if lhs[i].end < rhs[j].end { i += 1 } else { j += 1 }
        }
        return duration
    }

    /// PCM-only input has one contiguous, admitted physical window and no audio-file
    /// spans to materialize. Reuse the same product identity/attribution rules after the
    /// runtime validates its bounded window; never fabricate an audio chunk manifest.
    func assemblePCMWindow(
        attemptID: UUID,
        epoch: MeetingAnalysisEpochID,
        offset: TimeInterval,
        duration: TimeInterval,
        units: [MeetingFinalTextUnit],
        identityLinks: [MeetingSpeakerIdentityLink] = [],
        priorSpeakers: [MeetingSessionSpeaker] = [],
        confirmedLocalUserTokens: Set<MeetingBackendSpeakerToken> = [],
        activity: [MeetingBackendSpeakerActivity] = [],
        speakerAttributionPolicy: MeetingSpeakerAttributionPolicy? = .standard,
        contextualBarriers: [MeetingSpeakerAttributionContextBarrier] = [],
        voicedAdmissionUnitIDs: Set<String>? = nil
    ) throws -> MeetingPCMTranscriptBatch {
        guard offset.isFinite, offset >= 0, duration.isFinite, duration > 0,
              Set(units.map(\.id)).count == units.count,
              voicedAdmissionUnitIDs?.isSubset(of: Set(units.map(\.id))) ?? true,
              activity.allSatisfy({ $0.token.analysisEpochID == epoch
                      && MeetingEvidenceInterval.isValid(start: $0.start, end: $0.end)
                      && $0.end <= duration + 1e-6 && !$0.token.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              units.allSatisfy({ $0.trackID == epoch.trackID && $0.analysisEpochID == epoch
                      && $0.analysisStart.isFinite && $0.analysisEnd.isFinite
                      && $0.analysisStart >= 0 && $0.analysisEnd > $0.analysisStart
                      && $0.analysisEnd <= duration + 1e-6 && $0.analysisSpanIDs.isEmpty
                      && !$0.id.isEmpty && ($0.confidence.map { $0.isFinite && $0 >= 0 && $0 <= 1 } ?? true)
                      && $0.speaker.tokens.allSatisfy { $0.analysisEpochID == epoch && !$0.label.isEmpty } })
        else {
            throw MeetingAssemblyError.invalidCoverageReceiptInterval(receiptID: "pcm-window")
        }
        let emitted = units.map { ($0, MeetingAnalysisInterval(start: offset + $0.analysisStart, end: offset + $0.analysisEnd)) }
        let decisions = try speakerAttributionPolicy.map {
            try MeetingSpeakerAttribution.resolve(
                units: units,
                activity: activity,
                policy: $0,
                contextualBarriers: contextualBarriers
            )
        } ?? []
        let decisionsByID = Dictionary(uniqueKeysWithValues: decisions.map { ($0.unitID, $0) })
        let visible = emitted.filter { if case .ambiguous = $0.0.speaker { return false }; return true }
        let canonicalByToken = Dictionary(identityLinks.map { ($0.token, $0.canonicalToken) }, uniquingKeysWith: { first, _ in first })
        let localSpeakerIDs = Set(confirmedLocalUserTokens.map {
            Self.speakerID(attemptID: attemptID, token: canonicalByToken[$0] ?? $0)
        })
        // Owner verification covers the complete retained evidence for this attempt. A later
        // ambiguous voice must revoke an earlier owner label even when that speaker is absent
        // from this window. Keep canonical IDs and user-edited metadata unchanged.
        let reconciledPriorSpeakers = priorSpeakers.map { prior in
            var speaker = prior
            speaker.isLocalUser = localSpeakerIDs.contains(speaker.id)
            return speaker
        }
        let speakers = self.makeSpeakers(
            attemptID: attemptID,
            trackKinds: [epoch.trackID: .microphone],
            emitted: visible,
            identityLinks: identityLinks,
            priorSpeakers: reconciledPriorSpeakers,
            confirmedLocalUserTokens: confirmedLocalUserTokens,
            activity: activity,
            useVoicedAdmission: speakerAttributionPolicy?.enableVoicedSpeakerAdmission == true,
            useProvisionalIdentities: speakerAttributionPolicy?.enableProvisionalSpeakerIdentities == true,
            useStableSpeakerOpening: speakerAttributionPolicy?.enableStableSpeakerOpening == true,
            contextualBarriers: contextualBarriers,
            voicedAdmissionUnitIDs: voicedAdmissionUnitIDs
        )
        let speakerIDs = Dictionary(speakers.map { ($0.token, $0.speaker.id) }, uniquingKeysWith: { first, _ in first })
        let segments = emitted.map { unit, interval in
            let decision = decisionsByID[unit.id]
            let speakerID: SessionSpeakerID?
            let overlap: MeetingTranscriptOverlap
            if let decision {
                speakerID = decision.selectedToken.flatMap { speakerIDs[$0] }
                overlap = decision.relation == .simultaneous || decision.relation == .consecutive || decision.relation == .conflict ? .ambiguous : .none
            } else {
                switch unit.speaker {
                case let .assigned(token): speakerID = speakerIDs[token]; overlap = .none
                case .ambiguous: speakerID = nil; overlap = .ambiguous
                case .unassigned: speakerID = nil; overlap = .none
                }
            }
            return MeetingTranscriptSegment(
                id: Self.stableUUID("segment:\(attemptID.uuidString):\(unit.id)"),
                start: Self.mediaTime(interval.start), end: Self.mediaTime(interval.end),
                sourceTrackID: epoch.trackID, speakerID: speakerID, text: unit.text,
                revision: 0, status: .final, overlap: overlap, completeness: .complete,
                attributionState: speakerID != nil ? .assigned : (overlap == .ambiguous ? .overlappingSpeakers : .unassigned),
                nativePrecision: unit.precision,
                nativeUnitID: unit.id,
                nativeSpeakerAssignment: unit.speaker,
                nativeTiming: .init(start: interval.start, end: interval.end),
                nativeWordTimingProvenance: unit.wordTimingProvenance,
                speakerAttribution: decision.flatMap {
                    MeetingTranscriptSpeakerAttribution.readingSummary(decision: $0, speakerIDs: speakerIDs)
                },
                speakerIdentityIsProvisional: speakerID.flatMap { id in
                    speakers.first { $0.speaker.id == id }?.speaker.identityIsProvisional == true ? true : nil
                }
            )
        }
        var batch = MeetingPCMTranscriptBatch(
            segments: segments,
            speakers: speakers.map(\.speaker)
        )
        batch.speakerNameFormat = self.speakerNameFormat
        batch.speakers = batch.mergingSpeakers(into: reconciledPriorSpeakers, speakerNameFormat: self.speakerNameFormat)
        return batch
    }

    /// The bounded strict-memory owner supplies native voiced support earned across windows.
    /// Admit identity records only; ordinary per-word safety and mapping remain unchanged.
    func admitPCMIdentities(
        _ qualification: MeetingVoicedSpeakerAdmission,
        attemptID: UUID,
        epoch: MeetingAnalysisEpochID,
        priorSpeakers: [MeetingSessionSpeaker]
    ) throws -> [MeetingSessionSpeaker] {
        try Task.checkCancellation()
        guard qualification.attemptID == attemptID, qualification.epoch == epoch,
              qualification.tokens.count <= MeetingSpeakerVoiceSamples.maximumProfiles,
              qualification.tokens.allSatisfy({ $0.analysisEpochID == epoch && !$0.label.isEmpty })
        else {
            throw MeetingParakeetNemotronRuntimeError.invalidPCMWindow
        }
        let tokens = qualification.tokens.filter { token in
            let id = Self.speakerID(attemptID: attemptID, token: token), cluster = Self.scopedClusterID(for: token)
            // Do not resurrect a merged identity or replace conflicting/manual registry metadata.
            return !priorSpeakers.contains { ($0.id == id || $0.diarizationClusterID == cluster)
                && $0.identityIsProvisional != true
            }
        }
        let admitted = self.makeSpeakers(
            attemptID: attemptID,
            trackKinds: [epoch.trackID: .microphone],
            emitted: [],
            identityLinks: [],
            priorSpeakers: priorSpeakers,
            useVoicedAdmission: true,
            qualifiedNativeTokens: tokens
        ).map(\.speaker)
        try Task.checkCancellation()
        return admitted
    }

    /// Identity-only verification reuses the assembler's stable token mapping. It never mints
    /// another participant, edits aliases or reattributes already protected words.
    static func applyingLocalUserTokens(
        to speakers: [MeetingSessionSpeaker],
        attemptID: UUID,
        tokens: Set<MeetingBackendSpeakerToken>,
        speakerNameFormat: String = AppLocalization.text("Speaker %lld")
    ) -> [MeetingSessionSpeaker] {
        let IDs = Set(tokens.map { Self.speakerID(attemptID: attemptID, token: $0) })
        let updated = speakers.map { source in
            var speaker = source
            speaker.isLocalUser = IDs.contains(speaker.id)
            if speaker.isLocalUser, speaker.identityIsProvisional != nil { speaker.identityIsProvisional = false }
            return speaker
        }
        return MeetingSessionSpeaker.numberingGeneratedParticipants(updated, speakerNameFormat: speakerNameFormat)
    }

    private static func scopedClusterID(for token: MeetingBackendSpeakerToken) -> String {
        "\(token.analysisEpochID):\(token.label.precomposedStringWithCanonicalMapping)"
    }

    /// Reconciliation may validate an already admitted identity against this exact scope.
    /// Product identities are still admitted and created only by this assembler.
    static func speakerID(attemptID: UUID, token: MeetingBackendSpeakerToken) -> SessionSpeakerID {
        self.stableUUID("speaker:\(attemptID.uuidString):\(self.scopedClusterID(for: token))")
    }

    /// The protected publication owner supplies the first word of an unresolved bout. This
    /// is a product reading identity only; it carries no fabricated acoustic cluster or token.
    func provisionalPCMSpeaker(
        attemptID: UUID,
        epoch: MeetingAnalysisEpochID,
        firstWordID: MeetingTranscriptSegmentID,
        trackKind: MeetingAudioTrackKind = .microphone
    ) -> MeetingSessionSpeaker {
        .init(
            id: Self.stableUUID("provisional-speaker:\(attemptID):\(epoch):\(firstWordID)"),
            displayName: String(format: self.speakerNameFormat, Int64(1)),
            diarizationClusterID: nil,
            trackKind: trackKind,
            isLocalUser: false,
            identityCandidates: [],
            generatedParticipantNumber: 1,
            identityIsProvisional: true
        )
    }

    /// One fallback reading identity for a source scope, independent of pauses, transport
    /// chunks and ASR segmentation. It is never a voice profile or an owner-identification cue.
    func readingFallbackSpeaker(
        attemptID: UUID,
        epoch: MeetingAnalysisEpochID,
        trackKind: MeetingAudioTrackKind = .microphone
    ) -> MeetingSessionSpeaker {
        MeetingReadingSpeakerResolver.fallbackSpeaker(
            namespace: attemptID,
            scope: epoch,
            trackKind: trackKind,
            speakerNameFormat: self.speakerNameFormat
        )
    }

    private static func mediaTime(_ seconds: TimeInterval) -> MeetingMediaTime {
        MeetingMediaTime(value: Int64((max(0, seconds) * 1000).rounded()), timescale: 1000)
    }

    private nonisolated static func stableUUID(_ key: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

/// Speaker-only reconciliation after whole-recording analysis. Reuses canonical speaker
/// identity and coverage rules while retaining accepted text, redaction and segment provenance.
nonisolated enum MeetingPCMRecordingAttribution {
    static func assemble(
        transcript: MeetingPCMTranscriptBatch, activity: [MeetingBackendSpeakerActivity],
        epoch: MeetingAnalysisEpochID, attemptID: UUID, duration: TimeInterval,
        speakerNameFormat: String, confirmedLocalUserTokens: Set<MeetingBackendSpeakerToken> = [],
        speakerAttributionPolicy: MeetingSpeakerAttributionPolicy? = .standard
    ) throws -> MeetingPCMTranscriptBatch {
        guard duration.isFinite, duration > 0,
              transcript.segments.allSatisfy({ $0.sourceTrackID == epoch.trackID
                      && $0.start.seconds.isFinite && $0.end.seconds.isFinite
                      && $0.start.seconds >= 0 && $0.end.seconds > $0.start.seconds
                      && $0.end.seconds <= duration + 0.001
                      && ($0.nativeTiming.map { $0.start.isFinite && $0.end.isFinite && $0.start >= 0
                              && $0.end > $0.start && $0.end <= duration + 0.001
                      } ?? true) }),
              activity.allSatisfy({ $0.token.analysisEpochID == epoch && $0.start.isFinite && $0.end.isFinite
                      && $0.start >= 0 && $0.end > $0.start && $0.end <= duration + 1e-6 })
        else {
            throw MeetingParakeetNemotronRuntimeError.invalidPCMWindow
        }
        let rawUnits = transcript.segments.map { segment in
            MeetingFinalTextUnit(
                id: segment.nativeUnitID ?? segment.speakerAttribution?.unitID ?? "post-stop:\(segment.id)",
                trackID: epoch.trackID,
                analysisEpochID: epoch,
                precision: segment.nativePrecision ?? .utterance,
                text: segment.text,
                analysisStart: segment.nativeTiming?.start ?? segment.start.seconds,
                analysisEnd: segment.nativeTiming?.end ?? segment.end.seconds,
                speaker: .unassigned,
                analysisSpanIDs: [],
                confidence: nil,
                wordTimingProvenance: segment.nativeWordTimingProvenance
            )
        }
        let assignments = try MeetingSpeakerAttribution.acousticAssignments(
            units: rawUnits,
            activity: activity,
            policy: speakerAttributionPolicy ?? .standard
        )
        let units = try rawUnits.map { unit in
            guard let assignment = assignments[unit.id] else {
                throw MeetingSpeakerAttributionError.invalidUnit(unit.id)
            }
            return unit.assigningSpeaker(assignment)
        }
        func isManualSpeakerAssignment(_ segment: MeetingTranscriptSegment) -> Bool {
            if let explicit = segment.isUserSpeakerAssigned { return explicit }
            if segment.speakerIdentityIsProvisional == true,
               segment.isUserTextEdited != true, segment.originalText == nil { return false }
            guard speakerAttributionPolicy?.enableVoicedSpeakerAdmission == true,
                  let id = segment.speakerID, segment.speakerAttribution == nil,
                  segment.speakerAttributionInference == nil,
                  segment.revision > 0 || segment.isUserTextEdited == true else { return false }
            if segment.isUserTextEdited == true { return true }
            guard case let .assigned(token) = segment.nativeSpeakerAssignment else { return true }
            // A revision can come from privacy or prior automatic publication. An exact
            // native UUID is not itself proof that the user reassigned this word.
            return id != MeetingTranscriptAssembler.speakerID(attemptID: attemptID, token: token)
        }
        // Preserve original publication safety before reconstructing final native units.
        // A bounded unsafe envelope blocks contextual targets and cue paths, while its
        // independently supported acoustic assignment remains available for display.
        let contextualBarriers = transcript.segments.compactMap { segment -> MeetingSpeakerAttributionContextBarrier? in
            guard segment.status != .final || segment.completeness != .complete
                || segment.isEcho || segment.attributionState == .timingUncertain
                || isManualSpeakerAssignment(segment) else { return nil }
            return .init(analysisEpochID: epoch, interval: .init(
                start: segment.nativeTiming?.start ?? segment.start.seconds,
                end: segment.nativeTiming?.end ?? segment.end.seconds
            ))
        }
        // Canonical admission has the original publication/manual provenance here, before
        // reconstructing plain native units. A safe short lexical emission may sponsor its
        // actual voiced bout; an edited or conflicting source keeps only former envelope support.
        let voicedAdmissionUnitIDs = Set(transcript.segments.enumerated().compactMap { index, segment -> String? in
            guard segment.status == .final, segment.completeness == .complete, !segment.isEcho,
                  segment.attributionState != .timingUncertain, segment.isUserTextEdited != true,
                  segment.originalText == nil, segment.speakerAttributionInference == nil,
                  segment.nativePrecision == .word, segment.nativeUnitID?.isEmpty == false,
                  case let .assigned(nativeToken) = segment.nativeSpeakerAssignment,
                  nativeToken.analysisEpochID == epoch, assignments[rawUnits[index].id] == .assigned(nativeToken)
            else { return nil }
            if let summary = segment.speakerAttribution {
                guard summary.unitID == segment.nativeUnitID, summary.rawAssignment == segment.nativeSpeakerAssignment,
                      summary.rule.isIndependentAcousticSelection, summary.selectedSpeakerID == segment.speakerID,
                      let token = summary.selectedToken, summary.rawAssignment == .assigned(token),
                      segment.speakerID.map({ $0 == MeetingTranscriptAssembler.speakerID(attemptID: attemptID, token: token) }) ?? true
                else { return nil }
            } else {
                guard segment.revision == 0 else { return nil }
                if let id = segment.speakerID {
                    guard case let .assigned(token) = segment.nativeSpeakerAssignment,
                          id == MeetingTranscriptAssembler.speakerID(attemptID: attemptID, token: token) else { return nil }
                }
            }
            return rawUnits[index].id
        })
        // Canonical media times round to milliseconds. The last accepted boundary can
        // exceed the physical frame duration by at most that rounding quantum.
        let assemblyDuration = max(duration, transcript.segments.map { $0.end.seconds }.max() ?? duration)
        let attributed = try MeetingTranscriptAssembler(speakerNameFormat: speakerNameFormat)
            .assemblePCMWindow(
                attemptID: attemptID,
                epoch: epoch,
                offset: 0,
                duration: assemblyDuration,
                units: units,
                priorSpeakers: transcript.speakers,
                confirmedLocalUserTokens: confirmedLocalUserTokens,
                activity: activity,
                speakerAttributionPolicy: speakerAttributionPolicy,
                contextualBarriers: contextualBarriers,
                voicedAdmissionUnitIDs: voicedAdmissionUnitIDs
            )
        guard attributed.segments.count == transcript.segments.count else {
            throw MeetingParakeetNemotronRuntimeError.invalidPCMWindow
        }
        var result = transcript
        result.speakers = attributed.speakers
        for index in result.segments.indices {
            if isManualSpeakerAssignment(transcript.segments[index]),
               let id = transcript.segments[index].speakerID,
               transcript.speakers.contains(where: { $0.id == id && $0.mergedIntoSpeakerID == nil })
            {
                continue
            }
            result.segments[index].speakerID = attributed.segments[index].speakerID
            result.segments[index].overlap = attributed.segments[index].overlap
            result.segments[index].attributionState = transcript.segments[index].attributionState == .timingUncertain
                ? .timingUncertain : attributed.segments[index].attributionState
            result.segments[index].speakerAttributionInference = nil
            result.segments[index].nativePrecision = attributed.segments[index].nativePrecision
            result.segments[index].nativeUnitID = attributed.segments[index].nativeUnitID
            result.segments[index].nativeSpeakerAssignment = attributed.segments[index].nativeSpeakerAssignment
            result.segments[index].nativeTiming = attributed.segments[index].nativeTiming
            result.segments[index].nativeWordTimingProvenance = attributed.segments[index].nativeWordTimingProvenance
            result.segments[index].speakerAttribution = attributed.segments[index].speakerAttribution
            result.segments[index].speakerIdentityIsProvisional = attributed.segments[index].speakerIdentityIsProvisional
        }
        return result
    }
}
