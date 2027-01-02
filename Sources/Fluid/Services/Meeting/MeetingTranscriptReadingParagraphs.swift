import Foundation

nonisolated extension MeetingTranscriptExporter {
    /// A reading projection of timed fragments, not a replacement for canonical evidence.
    /// Every member retains its ID, text, revision and attribution for corrections and playback.
    struct DisplayParagraph: Identifiable, Equatable, Sendable {
        let segments: [MeetingTranscriptSegment]
        /// A legacy reading bridge is deliberately not persisted as a native assignment.
        var containsLegacySpeakerBridge = false
        /// A legacy incoming turn can begin with an unresolved source member. Keep its
        /// reading identity separate from that member's immutable stored evidence.
        var projectedSpeakerID: SessionSpeakerID? = nil
        /// Archive reading can supply one stable participant when no identity was ever saved.
        /// Original members remain unchanged, so correction and playback retain their revisions.
        var projectedSpeakerRecord: MeetingSessionSpeaker? = nil
        var projectedSpeakerIndex: Int? = nil
        /// Each displayed paragraph repeats its known participant beside its timestamp.
        /// An unresolved paragraph does not invent a participant header.
        var showsSpeakerLabel = true
        var id: MeetingTranscriptSegmentID { segments[0].id }
        var firstSegment: MeetingTranscriptSegment { segments[0] }
        var captionSegment: MeetingTranscriptSegment { segments.first(where: \.hasReadableContent) ?? segments[0] }
        let text: String

        init(segments: [MeetingTranscriptSegment], containsLegacySpeakerBridge: Bool = false,
             projectedSpeakerID: SessionSpeakerID? = nil) {
            self.segments = segments
            self.containsLegacySpeakerBridge = containsLegacySpeakerBridge
            self.projectedSpeakerID = projectedSpeakerID
            var previous: String?
            self.text = segments.reduce(into: "") { text, segment in
                // The words of this row were moved into an earlier one, which now ends right before the next.
                // Or it held only a sign that the model could not write.
                if segment.text.isEmpty, segment.heardText != nil || !segment.$text.saved.isEmpty { previous = text; return }
                text += Self.separator(after: previous, before: segment.text) + segment.text
                previous = segment.text
            }
        }

        static let closingPunctuation = ".,;:!?…)]}»"

        static func separator(after previous: String?, before next: String) -> String {
            guard let last = previous?.last, let first = next.first,
                  !last.isWhitespace, !first.isWhitespace else { return "" }
            if Self.closingPunctuation.contains(first) || "([{«".contains(last) { return "" }
            return " "
        }
    }

    /// A reading turn uses the selected participant's name. Contextual estimates remain on
    /// their canonical members without adding a qualifier to the visible participant label.
    static func speakerLabel(
        for paragraph: DisplayParagraph, in session: MeetingSession,
        speakerNames: [SessionSpeakerID: String], language: PichiInterfaceLanguage = .english,
        bundle: Bundle = .main
    ) -> String {
        if let speaker = paragraph.projectedSpeakerRecord {
            return self.speakerLabel(for: .estimated(.init(displayName: speaker.displayName,
                isLocalUser: speaker.isLocalUser, usesCustomDisplayName: speaker.usesCustomDisplayName,
                isProvisional: speaker.identityIsProvisional == true)), language: language, bundle: bundle)
        }
        if let projected = paragraph.projectedSpeakerID {
            let resolved = self.resolvedAliasID(projected, in: session)
            if session.activeSpeakers.contains(where: { $0.id == resolved }),
               let name = self.speakerName(resolved, in: session, speakerNames: speakerNames) {
                return self.speakerLabel(for: .estimated(name),
                    language: language, bundle: bundle)
            }
        }
        return self.speakerLabel(for: paragraph.captionSegment, in: session, speakerNames: speakerNames,
                                language: language, bundle: bundle)
    }

    static func captionLabel(
        for paragraph: DisplayParagraph, in session: MeetingSession,
        speakerNames: [SessionSpeakerID: String], language: PichiInterfaceLanguage = .english,
        bundle: Bundle = .main
    ) -> String? {
        guard paragraph.showsSpeakerLabel else { return nil }
        if paragraph.projectedSpeakerRecord != nil {
            return self.speakerLabel(for: paragraph, in: session, speakerNames: speakerNames,
                language: language, bundle: bundle)
        }
        if let projected = paragraph.projectedSpeakerID {
            guard let name = self.speakerName(projected, in: session, speakerNames: speakerNames) else { return nil }
            return self.speakerLabel(for: .estimated(name), language: language, bundle: bundle)
        }
        let label = self.speakerLabelValue(for: paragraph.captionSegment, in: session, speakerNames: speakerNames)
        let presentation = self.speakerPresentation(for: paragraph.captionSegment, in: session, speakerNames: speakerNames)
        guard presentation.hasReadableParticipant else { return nil }
        return self.speakerLabel(for: label, language: language, bundle: bundle)
    }

    /// Detailed evidence identities still drive correction rows and JSON. A readable turn is
    /// instead defined by the foreground speaker and meaningful uncertainty/background changes,
    /// not which individual word needed a neighbor rule or retained a suppressed candidate.
    static func paragraphIdentity(
        for segment: MeetingTranscriptSegment, legacySpeakerID: SessionSpeakerID?,
        in session: MeetingSession, speakerNames: [SessionSpeakerID: String]
    ) -> String {
        if segment.isUserSpeakerAssigned != true, let speakerID = segment.speakerID {
            let resolved = self.resolvedAliasID(speakerID, in: session)
            if let speaker = session.speakers.first(where: { $0.id == resolved && $0.mergedIntoSpeakerID == nil }), speaker.identityIsProvisional != nil {
                if speaker.identityIsProvisional == true {
                    return [resolved.uuidString, "provisional"].joined(separator: "|")
                }
                if segment.speakerIdentityIsProvisional == true {
                    return [resolved.uuidString, "assigned"].joined(separator: "|")
                }
            }
        }
        if let speaker = legacySpeakerID ?? segment.speakerID,
           legacySpeakerID != nil || segment.attributionState == nil || segment.attributionState == .assigned {
            return [self.resolvedAliasID(speaker, in: session).uuidString, "assigned"].joined(separator: "|")
        }
        return self.speakerLabelIdentity(for: segment, in: session, speakerNames: speakerNames)
    }

    static func chronological(_ segments: [MeetingTranscriptSegment]) -> [MeetingTranscriptSegment] {
        // A saved recording is nearly always in order, and sorting copies every word several times.
        guard !zip(segments, segments.dropFirst()).allSatisfy({ ($0.start, $0.end) <= ($1.start, $1.end) }) else { return segments }
        return segments.enumerated().sorted {
            ($0.element.start, $0.element.end, $0.offset) < ($1.element.start, $1.element.end, $1.offset)
        }.map(\.element)
    }

    private static func hasValidTiming(_ session: MeetingSession) -> Bool {
        session.transcriptSegments.allSatisfy {
            $0.start.seconds.isFinite && $0.end.seconds.isFinite && $0.start.seconds >= 0 && $0.end.seconds > $0.start.seconds
        }
    }

    /// Chronological positions of all stored words and the positions that overlap another word.
    /// Nil when two words share an identifier.
    private static func timeline(of session: MeetingSession, usesNativeTiming: Bool)
        -> (positions: [MeetingTranscriptSegmentID: Int], blocked: Set<Int>)? {
        let source = self.chronological(session.transcriptSegments)
        let positions = Dictionary(source.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        guard positions.count == source.count else { return nil }
        let blocked = MeetingSpeakerAttribution.overlappingIntervalIndices(source.map {
            let native = usesNativeTiming ? $0.nativeTiming : nil
            return .init(start: native?.start ?? $0.start.seconds, end: native?.end ?? $0.end.seconds)
        }, tolerance: MeetingSpeakerAttributionPolicy.standard.comparisonTolerance, checkpoint: { _ in })
        return (positions, blocked)
    }

    /// The words follow one another in the whole session on one track, and none of them is blocked.
    private static func isContiguous(_ range: ClosedRange<Int>, of segments: [MeetingTranscriptSegment],
                                     positions: [MeetingTranscriptSegmentID: Int], blocked: Set<Int>) -> Bool {
        let first = segments[range.lowerBound]
        guard let start = positions[first.id] else { return false }
        return range.allSatisfy {
            let position = start + $0 - range.lowerBound
            return positions[segments[$0].id] == position && !blocked.contains(position)
                && segments[$0].sourceTrackID == first.sourceTrackID
        }
    }

    /// An unreadable gap boundary counts as a gap.
    private static func hasCoverageGap(from first: MeetingTranscriptSegment, to last: MeetingTranscriptSegment,
                                       in session: MeetingSession) -> Bool {
        (session.transcriptCoverageGaps ?? []).contains {
            $0.trackID == first.sourceTrackID && (!$0.start.isFinite || !$0.end.isFinite
                || ($0.start < last.end.seconds && $0.end > first.start.seconds))
        }
    }

    /// Reading ownership follows a continuing participant across a bounded mixed bout. This
    /// is the same contextual convention as the canonical resolver, not new voice evidence.
    private static func mainSpeakerReadingOwners(
        for segments: [MeetingTranscriptSegment], in session: MeetingSession,
        recoveredOwners: [MeetingTranscriptSegmentID: SessionSpeakerID] = [:]
    ) -> [MeetingTranscriptSegmentID: SessionSpeakerID] {
        guard segments.count >= 3 else { return [:] }
        func safe(_ value: MeetingTranscriptSegment) -> Bool {
            let automaticRevision = value.nativePrecision == .word && value.nativeUnitID != nil
                && value.speakerAttribution.map { $0.unitID == value.nativeUnitID
                    && $0.rawAssignment == value.nativeSpeakerAssignment } == true
            return (value.revision == 0 || automaticRevision) && value.originalText == nil
                && value.isUserTextEdited != true && value.isUserSpeakerAssigned != true && value.status == .final
                && value.completeness == .complete && !value.isEcho && value.attributionState != .timingUncertain
                && value.speakerAttribution?.relation != .conflict && value.speakerAttribution?.rule != .barrier
                && value.speakerAttribution?.rule != .conflict
        }
        func isInterruption(_ value: MeetingTranscriptSegment) -> Bool {
            value.attributionState == .overlappingSpeakers || value.overlap == .ambiguous
                || value.speakerAttribution?.rule == .briefInterruption
                || value.speakerAttribution?.relation == .simultaneous
        }
        let interruptions = segments.map { safe($0) && isInterruption($0) }
        // A continuation run must contain an interruption. Avoid building a complete
        // timeline and anchor index for ordinary uninterrupted conversations.
        guard interruptions.contains(true) else { return [:] }
        guard self.hasValidTiming(session),
              let (positions, blocked) = self.timeline(of: session, usesNativeTiming: false) else { return [:] }
        let active = Set(session.activeSpeakers.map(\.id))
        let anchors: [SessionSpeakerID?] = segments.enumerated().map { index, value in
            guard safe(value), value.hasReadableContent, value.speakerAttributionInference == nil else { return nil }
            // Older continuation policies could override a clean native reply. Its exact
            // recovered token/UUID mapping is an original acoustic anchor, not the old
            // contextual choice. Do not let a second reading pass swallow it again.
            if let recovered = recoveredOwners[value.id], let summary = value.speakerAttribution,
               summary.rule == .mainSpeakerContinuation, summary.relation == .single,
               summary.background.isEmpty, value.overlap == .none,
               case let .assigned(token) = value.nativeSpeakerAssignment,
               summary.rawAssignment == .assigned(token), summary.selectedToken != token {
                return recovered
            }
            guard value.attributionState == nil || value.attributionState == .assigned else { return nil }
            if let summary = value.speakerAttribution {
                guard summary.rule.isIndependentAcousticSelection, summary.selectedSpeakerID == value.speakerID,
                      summary.unitID == value.nativeUnitID, summary.rawAssignment == value.nativeSpeakerAssignment,
                      let token = summary.selectedToken, token.analysisEpochID.trackID == value.sourceTrackID,
                      summary.rawAssignment == .assigned(token) else { return nil }
            } else {
                guard !interruptions[index], value.revision == 0 else { return nil }
            }
            return self.resolvedSpeakerID(value.speakerID, in: session, activeSpeakerIDs: active)
        }
        let candidates = segments.map(safe)
        guard let runs = try? MeetingSpeakerAttribution.continuingSpeakerRuns(
            intervals: segments.map { .init(start: $0.start.seconds, end: $0.end.seconds) },
            candidates: candidates, interruptions: interruptions, anchorIdentities: anchors, policy: .standard)
        else { return [:] }
        var owners: [MeetingTranscriptSegmentID: SessionSpeakerID] = [:]
        for run in runs {
            let range = run.before...run.after
            let first = segments[run.before], last = segments[run.after]
            guard let owner = anchors[run.before],
                  self.isContiguous(range, of: segments, positions: positions, blocked: blocked),
                  !self.hasCoverageGap(from: first, to: last, in: session) else { continue }
            let epochs = Set(range.flatMap { index in
                (segments[index].nativeSpeakerAssignment?.tokens
                    ?? segments[index].speakerAttribution?.rawAssignment.tokens ?? []).map(\.analysisEpochID)
            })
            guard epochs.count <= 1 else { continue }
            for index in run.first...run.last { owners[segments[index].id] = owner }
        }
        return owners
    }

    /// Streaming can commit a contextual token before that voice has enough clean support
    /// to admit a participant. Later words admit its identity, but the committed word keeps
    /// its original missing UUID. Complete only that mapping for reading, using independent
    /// native anchors. This does not select a voice, replay neighbor rules across pauses or
    /// change stored evidence. A revision can be an automatic identity patch, not a user edit;
    /// explicit speaker corrections clear the summary, and manual text provenance survives PII.
    private static func unmappedCanonicalReadingOwners(
        for segments: [MeetingTranscriptSegment], in session: MeetingSession
    ) -> [MeetingTranscriptSegmentID: SessionSpeakerID] {
        // Both the native repair and neighbor passes require native evidence.
        guard segments.contains(where: { $0.nativeSpeakerAssignment != nil }) else { return [:] }
        let active = Set(session.activeSpeakers.map(\.id))
        func safeNative(_ segment: MeetingTranscriptSegment) -> Bool {
            guard segment.status == .final, segment.completeness == .complete, !segment.isEcho,
                  segment.originalText == nil, segment.isUserTextEdited != true, segment.isUserSpeakerAssigned != true,
                  segment.attributionState != .timingUncertain,
                  segment.speakerAttributionInference == nil, segment.revision >= 0,
                  segment.start.seconds.isFinite, segment.end.seconds.isFinite,
                  segment.start.seconds >= 0, segment.end.seconds > segment.start.seconds,
                  let timing = segment.nativeTiming, timing.start.isFinite, timing.end.isFinite,
                  timing.start >= 0, timing.end > timing.start,
                  segment.nativePrecision == .word, segment.nativeUnitID?.isEmpty == false,
                  segment.nativeSpeakerAssignment != nil else { return false }
            return true
        }
        func evidence(_ segment: MeetingTranscriptSegment) -> MeetingTranscriptSpeakerAttribution? {
            guard safeNative(segment), let nativeID = segment.nativeUnitID,
                  let native = segment.nativeSpeakerAssignment, let summary = segment.speakerAttribution,
                  summary.unitID == nativeID, summary.rawAssignment == native,
                  summary.rule != .barrier, summary.rule != .conflict, summary.relation != .conflict,
                  summary.selectedToken.map({ $0.analysisEpochID.trackID == segment.sourceTrackID }) ?? true
            else { return nil }
            return summary
        }
        func anchorToken(_ segment: MeetingTranscriptSegment) -> MeetingBackendSpeakerToken? {
            guard safeNative(segment), segment.hasReadableContent, segment.attributionState == .assigned,
                  let native = segment.nativeSpeakerAssignment, case let .assigned(token) = native,
                  token.analysisEpochID.trackID == segment.sourceTrackID,
                  self.resolvedSpeakerID(segment.speakerID, in: session, activeSpeakerIDs: active) != nil
            else { return nil }
            if let summary = evidence(segment) {
                guard summary.rule.isIndependentAcousticSelection,
                      summary.selectedToken == token, summary.selectedSpeakerID == segment.speakerID else { return nil }
            } else {
                // Revised nil-summary rows can be manual assignments. Only pristine compact
                // native evidence establishes a new acoustic anchor without a summary.
                guard segment.speakerAttribution == nil, segment.revision == 0, segment.overlap == .none else { return nil }
            }
            return token
        }
        var identities: [MeetingBackendSpeakerToken: Set<SessionSpeakerID>] = [:]
        for segment in session.transcriptSegments {
            guard let token = anchorToken(segment),
                  let id = self.resolvedSpeakerID(segment.speakerID, in: session, activeSpeakerIDs: active) else { continue }
            identities[token, default: []].insert(id)
        }
        var owners: [MeetingTranscriptSegmentID: SessionSpeakerID] = [:]
        for segment in segments {
            // Repair only the reading projection of an old demonstrable policy override.
            // Names, stored IDs, native timing and the canonical JSON remain untouched.
            // A clean independent token must map uniquely through original native anchors.
            if let summary = evidence(segment), summary.rule == .mainSpeakerContinuation,
               summary.relation == .single, summary.background.isEmpty, segment.overlap == .none,
               summary.selectedSpeakerID == segment.speakerID,
               case let .assigned(nativeToken) = segment.nativeSpeakerAssignment,
               nativeToken.analysisEpochID.trackID == segment.sourceTrackID,
               summary.selectedToken != nativeToken,
               !self.hasCoverageGap(from: segment, to: segment, in: session),
               let mapped = identities[nativeToken], mapped.count == 1 {
                owners[segment.id] = mapped.first
                continue
            }
            guard segment.speakerID == nil, let summary = evidence(segment),
                  summary.selectedSpeakerID == nil, let token = summary.selectedToken,
                  let mapped = identities[token], mapped.count == 1,
                  segment.attributionState == .unassigned || segment.attributionState == .overlappingSpeakers
            else { continue }
            // The voice can already be independently selected while its participant UUID
            // was not admitted yet. Complete only that exact native token's unique mapping.
            if summary.rule.isIndependentAcousticSelection, summary.rawAssignment == .assigned(token) {
                owners[segment.id] = mapped.first
                continue
            }
            switch summary.rule {
            case .neighborAgreement, .incomingSpeaker, .boundaryContinuation, .mainSpeakerContinuation:
                owners[segment.id] = mapped.first
            default: break
            }
        }
        // Reuse canonical bounded neighbor admission for original unresolved evidence. Acoustic
        // selections can anchor this pass; none of its contextual results become new anchors.
        let anchors = segments.map { segment -> MeetingBackendSpeakerToken? in
            guard let token = anchorToken(segment), identities[token]?.count == 1 else { return nil }
            return token
        }
        let eligible = segments.map { segment -> Bool in
            guard safeNative(segment), segment.speakerID == nil,
                  segment.attributionState == .unassigned || segment.attributionState == .overlappingSpeakers else { return false }
            if let summary = segment.speakerAttribution {
                guard evidence(segment) != nil, summary.selectedToken == nil else { return false }
                if summary.rule == .ambiguous, case let .ambiguous(tokens) = summary.rawAssignment {
                    return Set(tokens).count >= 2
                }
                return summary.rawAssignment == .unassigned && summary.relation == .none && summary.candidates.isEmpty
            }
            return segment.revision == 0 && segment.nativeSpeakerAssignment == .unassigned
        }
        guard eligible.contains(true) else { return owners }
        let candidateTokens = segments.map { segment in
            Set((segment.nativeSpeakerAssignment?.tokens ?? [])
                + (segment.speakerAttribution?.candidates.map(\.token) ?? [])
                + (segment.speakerAttribution?.background.map(\.token) ?? []))
        }
        let intervals = segments.map { MeetingSpeakerAttributionInterval(start: $0.nativeTiming?.start ?? $0.start.seconds,
                                                                          end: $0.nativeTiming?.end ?? $0.end.seconds) }
        let runs = (try? MeetingSpeakerAttribution.neighborRuns(intervals: intervals, eligible: eligible,
            anchorIdentities: anchors, candidateIdentities: candidateTokens, policy: .standard)) ?? []
        guard let (positions, blocked) = self.timeline(of: session, usesNativeTiming: true) else { return owners }
        // A new turn can begin with unsupported words before its first independent voice.
        // Reuse the incoming-neighbor reading convention both at the start of a session
        // and after a proven pause from an independent prior turn. Nearby outgoing speech
        // still needs the ordinary two-sided rule. This is an estimated reading owner;
        // neither acoustic evidence nor the finite unknown horizon changes.
        let policy = MeetingSpeakerAttributionPolicy.standard
        var incomingPosition = 0
        while incomingPosition < segments.count {
            func unsupported(_ index: Int) -> Bool {
                eligible[index] && candidateTokens[index].isEmpty && segments[index].nativeSpeakerAssignment == .unassigned
                    && segments[index].attributionState == .unassigned && segments[index].overlap == .none
            }
            guard unsupported(incomingPosition) else { incomingPosition += 1; continue }
            let first = incomingPosition
            while incomingPosition < segments.count, unsupported(incomingPosition) { incomingPosition += 1 }
            guard incomingPosition < segments.count, let token = anchors[incomingPosition],
                  let id = identities[token]?.first else { continue }
            let scopeStart: Int
            var isTinySameSpeakerResidual = false
            if first == 0 {
                guard positions[segments[first].id] == 0 else { continue }
                scopeStart = first
            } else {
                guard let previous = anchors[first - 1], previous.analysisEpochID == token.analysisEpochID else { continue }
                // A tiny unsupported word can sit at an ASR window edge far from the
                // surrounding voiced words. Matching independent original voices on both
                // sides keep this residual in the same reading turn across silence. Reuse
                // the existing residual cap, without extending acoustic neighbor inference
                // or changing the unsupported word's native assignment or timestamp.
                let range = (first - 1)...incomingPosition
                isTinySameSpeakerResidual = previous == token
                    && intervals[incomingPosition - 1].end - intervals[first].start
                        <= policy.maximumBoundaryResidualSeconds + policy.comparisonTolerance
                    && (first..<incomingPosition).allSatisfy {
                        segments[$0].hasLexicalContent
                    }
                    && range.allSatisfy { index in
                        let word = segments[index]
                        return word.overlap == .none
                            && (word.speakerAttribution.map { $0.relation == .none || $0.relation == .single } ?? true)
                            && abs(intervals[index].start - word.start.seconds) <= 0.001
                            && abs(intervals[index].end - word.end.seconds) <= 0.001
                    }
                guard isTinySameSpeakerResidual
                    || intervals[first].start - intervals[first - 1].end
                        > policy.maximumNeighborGapSeconds + policy.comparisonTolerance else { continue }
                scopeStart = first - 1
            }
            let head = segments[scopeStart], incoming = segments[incomingPosition]
            let range = scopeStart...incomingPosition
            guard isTinySameSpeakerResidual || intervals[incomingPosition].start - intervals[first].start
                    <= policy.maximumUnknownRunSeconds + policy.comparisonTolerance,
                  self.isContiguous(range, of: segments, positions: positions, blocked: blocked),
                  !self.hasCoverageGap(from: head, to: incoming, in: session) else { continue }
            for index in first..<incomingPosition { owners[segments[index].id] = id }
        }
        for run in runs {
            let range = run.before...run.after, first = segments[run.before], last = segments[run.after]
            guard let token = anchors[run.after], let id = identities[token]?.first,
                  self.isContiguous(range, of: segments, positions: positions, blocked: blocked),
                  !self.hasCoverageGap(from: first, to: last, in: session) else { continue }
            let epochs = Set(range.flatMap { index in
                (segments[index].nativeSpeakerAssignment?.tokens ?? []) + [anchors[index]].compactMap { $0 }
            }.map(\.analysisEpochID))
            guard epochs.count == 1 else { continue }
            for index in run.first...run.last { owners[segments[index].id] = id }
        }
        return owners
    }

    /// A very short unsupported lexical tail next to an independent outgoing word can
    /// remain outside both voices at an ASR window edge. Keep that residual with its
    /// adjacent outgoing reading turn only when a separated following word proves the
    /// same source epoch. Punctuation alone attaches typographically to the prior turn.
    /// Neither convention creates acoustic evidence or changes any canonical member.
    private static func boundaryReadingOwners(
        for segments: [MeetingTranscriptSegment], in session: MeetingSession,
        existingOwners: [MeetingTranscriptSegmentID: SessionSpeakerID]
    ) -> [MeetingTranscriptSegmentID: SessionSpeakerID] {
        guard segments.count >= 2, segments.contains(where: {
            $0.speakerID == nil && $0.attributionState == .unassigned && $0.nativeSpeakerAssignment == .unassigned
        }) else { return [:] }
        let policy = MeetingSpeakerAttributionPolicy.standard
        guard self.hasValidTiming(session),
              let (positions, blocked) = self.timeline(of: session, usesNativeTiming: true) else { return [:] }
        let active = Set(session.activeSpeakers.map(\.id))
        func safe(_ word: MeetingTranscriptSegment, allowsRevisedCompactTiming: Bool = false) -> Bool {
            guard word.revision >= 0, !word.text.isEmpty || word.hasLexicalContent,
                  word.status == .final, word.completeness == .complete, !word.isEcho,
                  word.originalText == nil, word.isUserTextEdited != true, word.isUserSpeakerAssigned != true,
                  word.attributionState != .timingUncertain, word.overlap == .none,
                  word.nativePrecision == .word, word.nativeUnitID?.isEmpty == false,
                  let timing = word.nativeTiming, timing.start.isFinite, timing.end.isFinite,
                  timing.start >= 0, timing.end > timing.start,
                  abs(timing.start - word.start.seconds) <= 0.001,
                  abs(timing.end - word.end.seconds) <= 0.001,
                  word.speakerAttributionInference == nil else { return false }
            if let summary = word.speakerAttribution {
                return summary.unitID == word.nativeUnitID && summary.rawAssignment == word.nativeSpeakerAssignment
                    && summary.rule != .barrier && summary.rule != .conflict && summary.relation != .conflict
            }
            // An automatically revised compact row can prove following native timing/epoch,
            // but cannot become a new outgoing ownership anchor without its summary.
            return word.revision == 0 || allowsRevisedCompactTiming
        }
        func anchor(_ word: MeetingTranscriptSegment) -> (SessionSpeakerID, MeetingBackendSpeakerToken)? {
            guard safe(word), word.hasReadableContent, word.attributionState == .assigned,
                  let id = self.resolvedSpeakerID(word.speakerID, in: session, activeSpeakerIDs: active),
                  case let .assigned(token) = word.nativeSpeakerAssignment,
                  token.analysisEpochID.trackID == word.sourceTrackID else { return nil }
            if let summary = word.speakerAttribution {
                guard summary.rule.isIndependentAcousticSelection, summary.selectedToken == token,
                      summary.selectedSpeakerID == word.speakerID else { return nil }
            }
            return (id, token)
        }
        func eligible(_ word: MeetingTranscriptSegment) -> Bool {
            guard safe(word), word.speakerID == nil, existingOwners[word.id] == nil,
                  word.attributionState == .unassigned, word.nativeSpeakerAssignment == .unassigned else { return false }
            guard let summary = word.speakerAttribution else { return true }
            return summary.selectedToken == nil && summary.selectedSpeakerID == nil
                && summary.relation == .none && summary.candidates.isEmpty && summary.background.isEmpty
        }
        func punctuation(_ word: MeetingTranscriptSegment) -> Bool {
            let scalars = word.text.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars
            return !scalars.isEmpty && scalars.allSatisfy { DisplayParagraph.closingPunctuation.unicodeScalars.contains($0) }
        }
        var owners: [MeetingTranscriptSegmentID: SessionSpeakerID] = [:]
        var position = 0
        while position < segments.count {
            guard eligible(segments[position]) else { position += 1; continue }
            let first = position
            while position < segments.count, eligible(segments[position]) { position += 1 }
            let last = position - 1
            guard first > 0, let (owner, token) = anchor(segments[first - 1]) else { continue }
            let prior = segments[first - 1], head = segments[first], tail = segments[last]
            guard existingOwners[prior.id].map({ $0 == owner }) ?? true,
                  self.isContiguous((first - 1)...last, of: segments, positions: positions, blocked: blocked),
                  !self.hasCoverageGap(from: prior, to: tail, in: session) else { continue }
            let gap = head.start.seconds - prior.end.seconds
            guard gap >= -policy.comparisonTolerance else { continue }
            let allPunctuation = (first...last).allSatisfy { punctuation(segments[$0]) }
            if allPunctuation {
                // This is typography, not a claim that a voice spoke punctuation in silence.
                guard tail.end.seconds - prior.end.seconds <= policy.maximumUnknownRunSeconds
                    + policy.comparisonTolerance else { continue }
            } else {
                guard (first...last).allSatisfy({ punctuation(segments[$0])
                        || segments[$0].hasLexicalContent }),
                      tail.end.seconds - head.start.seconds <= policy.maximumBoundaryResidualSeconds
                        + policy.comparisonTolerance,
                      gap <= policy.maximumBoundaryResidualSeconds + policy.comparisonTolerance,
                      position < segments.count else { continue }
                let next = segments[position]
                guard safe(next, allowsRevisedCompactTiming: true), next.attributionState == .assigned,
                      self.resolvedSpeakerID(next.speakerID, in: session, activeSpeakerIDs: active) != nil,
                      next.start.seconds - tail.end.seconds > policy.maximumNeighborGapSeconds
                        + policy.comparisonTolerance,
                      self.isContiguous((first - 1)...position, of: segments, positions: positions, blocked: blocked),
                      case let .assigned(nextToken) = next.nativeSpeakerAssignment,
                      nextToken.analysisEpochID == token.analysisEpochID,
                      !self.hasCoverageGap(from: prior, to: next, in: session) else { continue }
            }
            for index in first...last { owners[segments[index].id] = owner }
        }
        return owners
    }

    /// Pre-canonical archives have no native word precision or activity to replay. A completed,
    /// untouched legacy gap between known speakers uses the shared bounded neighbor admission:
    /// equal neighbors keep that voice, different neighbors select the incoming voice. Unsafe
    /// or manual evidence remains a boundary. No stored word, ID, timing or policy is rewritten.
    private static func legacyReadingBridges(
        for segments: [MeetingTranscriptSegment], in session: MeetingSession
    ) -> [MeetingTranscriptSegmentID: SessionSpeakerID] {
        // Pipeline 14 introduced canonical word-attribution provenance. Missing provenance in
        // a current attempt must never opt it into compatibility inference.
        guard session.state == .completed, session.endedAt != nil,
              session.transcriptIsComplete != false, session.transcriptCoverageGaps?.isEmpty != false,
              session.resultSidecarReference == nil, let attempt = session.processingAttempts.last,
              attempt.stage == .completed, attempt.completedAt != nil, attempt.errorCode == nil,
              attempt.pipelineVersion > 0, attempt.pipelineVersion < 14 else { return [:] }
        guard self.hasValidTiming(session),
              let (positions, blocked) = self.timeline(of: session, usesNativeTiming: false) else { return [:] }
        let active = Set(session.activeSpeakers.map(\.id))
        func untouched(_ segment: MeetingTranscriptSegment) -> Bool {
            segment.revision == 0 && segment.originalText == nil && segment.isUserTextEdited != true
                && segment.isUserSpeakerAssigned != true && segment.status == .final
                && segment.completeness == .complete && !segment.isEcho
                && segment.nativePrecision == nil && segment.nativeTiming == nil && segment.nativeUnitID == nil
                && segment.nativeSpeakerAssignment == nil && segment.speakerAttribution == nil
                && segment.nativeWordTimingProvenance == nil
                && segment.speakerAttributionInference == nil
        }
        func unknown(_ segment: MeetingTranscriptSegment) -> Bool {
            untouched(segment) && segment.speakerID == nil
                && (segment.attributionState == .unassigned && segment.overlap == .none
                    || segment.attributionState == .overlappingSpeakers)
        }
        func anchor(_ segment: MeetingTranscriptSegment) -> SessionSpeakerID? {
            guard untouched(segment), segment.hasReadableContent, segment.overlap == .none, segment.attributionState == .assigned,
                  let speaker = segment.speakerID,
                  self.resolvedSpeakerID(speaker, in: session, activeSpeakerIDs: active) != nil else { return nil }
            return speaker
        }
        var bridges: [MeetingTranscriptSegmentID: SessionSpeakerID] = [:]
        var position = 0
        while position < segments.count {
            guard unknown(segments[position]) else { position += 1; continue }
            let first = position
            while position < segments.count, unknown(segments[position]) { position += 1 }
            guard first > 0, position < segments.count,
                  let preceding = anchor(segments[first - 1]),
                  let incoming = anchor(segments[position]) else { continue }
            let range = (first - 1)...position
            guard self.isContiguous(range, of: segments, positions: positions, blocked: blocked),
                  MeetingSpeakerAttribution.admitsNeighborRun(range.map {
                      .init(start: segments[$0].start.seconds, end: segments[$0].end.seconds)
                  }, policy: .standard,
                  sameSpeaker: self.resolvedAliasID(preceding, in: session)
                    == self.resolvedAliasID(incoming, in: session)) else { continue }
            for index in first..<position { bridges[segments[index].id] = incoming }
        }
        return bridges
    }

    /// The resolver leaves direct assignments to active, named participants alone.
    /// Aliases, provisional participants and contextual choices still need the full pass.
    static func hasDirectReadingOwners(_ source: [MeetingTranscriptSegment], speakers: [MeetingSessionSpeaker]) -> Bool {
        // Even unused records can participate in placeholder retirement and
        // numbering. Keep those and ambiguous legacy IDs on the regular path.
        var direct = Set<SessionSpeakerID>()
        for speaker in speakers {
            guard speaker.mergedIntoSpeakerID == nil, speaker.identityIsProvisional != true,
                  speaker.generatedParticipantNumber == nil, direct.insert(speaker.id).inserted,
                  !speaker.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        }
        return source.allSatisfy { word in
            guard word.attributionState == .assigned, let id = word.speakerID else { return false }
            return direct.contains(id) && word.speakerAttribution?.rule != .readingParticipantContext
        }
    }

    /// Input order is retained. Callers supply chronological, non-echo segments.
    /// Unresolved fragments retain their uncertainty on canonical members. Readable captions
    /// omit an unsupported participant name instead of exposing an unknown/source label.
    /// Identified speaker/state changes and source/evidence changes stay boundaries. Short safe
    /// gaps in untouched pre-canonical archives retain the legacy projection's estimate marker.
    /// Buffer size,
    /// elapsed time, pauses and line breaks are not evidence of a new speaker turn. Explicit line
    /// breaks remain in the text inside a turn without creating a second speaker header.
    static func displayParagraphs(for segments: [MeetingTranscriptSegment], in session: MeetingSession,
                                  language: PichiInterfaceLanguage = AppLocalization.language) -> [DisplayParagraph] {
        let names = Dictionary(uniqueKeysWithValues: session.activeSpeakers.map { ($0.id, $0.displayName) })
        let legacyBridges = self.legacyReadingBridges(for: segments, in: session)
        let canonicalMappings = self.unmappedCanonicalReadingOwners(for: segments, in: session)
        let continuations = self.mainSpeakerReadingOwners(for: segments, in: session, recoveredOwners: canonicalMappings)
        let contextualOwners = legacyBridges.merging(canonicalMappings) { _, canonical in canonical }
            .merging(continuations) { _, continuation in continuation }
        var readingOwners = contextualOwners.merging(self.boundaryReadingOwners(
            for: segments, in: session, existingOwners: contextualOwners)) { contextual, _ in contextual }
        var readingSpeakers = session.speakers
        let source = session.transcriptSegments.isEmpty ? segments : session.transcriptSegments
        if session.speakerLabelsEnabled != false,
           !readingOwners.isEmpty || !self.hasDirectReadingOwners(source, speakers: session.speakers) {
            let projected = source.map { original -> MeetingTranscriptSegment in
                guard let id = readingOwners[original.id], original.isUserSpeakerAssigned != true else { return original }
                var value = original
                value.speakerID = id
                value.speakerAttribution = .init(readingParticipant: id, source: original, policy: .standard)
                return value
            }
            var barriers: [MeetingAudioTrackID: [MeetingSpeakerAttributionInterval]] = [:]
            for gap in session.transcriptCoverageGaps ?? [] where gap.start.isFinite && gap.end.isFinite && gap.end > gap.start {
                barriers[gap.trackID, default: []].append(.init(start: gap.start, end: gap.end))
            }
            let format = AppLocalization.text("Speaker %lld", language: language, bundle: .main)
            let scopes = MeetingReadingSpeakerResolver.readingScopes(for: source)
            if let reading = try? MeetingReadingSpeakerResolver.resolve(segments: projected, speakers: session.speakers,
                barriersByTrack: barriers, scopeForSegment: { scopes[$0.id] },
                fallbackSpeaker: { scope in
                    MeetingReadingSpeakerResolver.fallbackSpeaker(namespace: session.id, scope: scope,
                        trackKind: session.audioTracks.first { $0.id == scope.trackID }?.kind ?? .microphone,
                        speakerNameFormat: format)
                }) {
                readingSpeakers = MeetingSessionSpeaker.numberingGeneratedParticipants(reading.speakers, speakerNameFormat: format)
                for (original, resolved) in zip(source, reading.segments) {
                    if readingOwners[original.id] == nil, let id = resolved.speakerID, original.hasReadableContent,
                       original.speakerID != id || original.attributionState != .assigned {
                        readingOwners[original.id] = id
                    }
                }
            }
        }
        let readingSpeakerIndices = Dictionary(readingSpeakers.enumerated().map { ($0.element.id, $0.offset) },
                                               uniquingKeysWith: { first, _ in first })
        // Nonlexical members are typography only when adjacent to actual readable speech.
        // Preserve the original members and timing, but never let their unsupported identity
        // open a paragraph. Standalone artifacts remain available in canonical JSON/evidence.
        var typographyAnchors: [MeetingTranscriptSegmentID: MeetingTranscriptSegment] = [:]
        let maximumGap = MeetingSpeakerAttributionPolicy.standard.maximumNeighborGapSeconds
        var typographyIndex = 0
        while typographyIndex < segments.count {
            guard !segments[typographyIndex].hasReadableContent else { typographyIndex += 1; continue }
            let first = typographyIndex
            while typographyIndex + 1 < segments.count, !segments[typographyIndex + 1].hasReadableContent {
                typographyIndex += 1
            }
            let last = typographyIndex
            typographyIndex += 1
            let neighbors = [first - 1, last + 1].filter { segments.indices.contains($0) }
            for neighbor in neighbors {
                let anchor = segments[neighbor]
                let gap = neighbor < first ? segments[first].start.seconds - anchor.end.seconds
                    : anchor.start.seconds - segments[last].end.seconds
                let start = min(anchor.start.seconds, segments[first].start.seconds)
                let end = max(anchor.end.seconds, segments[last].end.seconds)
                guard anchor.hasReadableContent, gap >= -0.001, gap <= maximumGap,
                      segments[last].end.seconds - segments[first].start.seconds
                        <= MeetingSpeakerAttributionPolicy.standard.maximumUnknownRunSeconds,
                      (first...last).allSatisfy({
                          let value = segments[$0]
                          let priorGap = $0 > first ? value.start.seconds - segments[$0 - 1].end.seconds : 0
                          return anchor.sourceTrackID == value.sourceTrackID && anchor.status == value.status
                              && anchor.completeness == value.completeness && anchor.isEcho == value.isEcho
                              && priorGap >= -0.001 && priorGap <= maximumGap
                      }),
                      !(session.transcriptCoverageGaps ?? []).contains(where: {
                          $0.trackID == anchor.sourceTrackID && $0.start < end && $0.end > start
                      }) else { continue }
                for index in first...last { typographyAnchors[segments[index].id] = anchor }
                break
            }
        }
        func readingIdentity(_ segment: MeetingTranscriptSegment) -> String {
            let anchor = typographyAnchors[segment.id] ?? segment
            return paragraphIdentity(for: anchor, legacySpeakerID: readingOwners[anchor.id], in: session, speakerNames: names)
        }
        var paragraphs: [DisplayParagraph] = []
        var members: [MeetingTranscriptSegment] = []
        var containsLegacyBridge = false
        var projectedSpeakerID: SessionSpeakerID?
        for segment in segments {
            guard segment.hasReadableContent || typographyAnchors[segment.id] != nil || readingOwners[segment.id] != nil else { continue }
            let startsParagraph = members.last.map { previous in
                let bothUnknown = previous.speakerID == nil && segment.speakerID == nil
                    && readingOwners[previous.id] == nil && readingOwners[segment.id] == nil
                return ((!bothUnknown || previous.speakerAttribution != nil || segment.speakerAttribution != nil)
                    && readingIdentity(previous) != readingIdentity(segment))
                    || previous.sourceTrackID != segment.sourceTrackID
                    || previous.status != segment.status || previous.completeness != segment.completeness
                    || previous.isEcho != segment.isEcho
            } ?? false
            if startsParagraph {
                paragraphs.append(DisplayParagraph(segments: members, containsLegacySpeakerBridge: containsLegacyBridge,
                                                   projectedSpeakerID: projectedSpeakerID))
                members = []
                containsLegacyBridge = false
            }
            if members.isEmpty || projectedSpeakerID == nil { projectedSpeakerID = readingOwners[segment.id] }
            members.append(segment)
            containsLegacyBridge = containsLegacyBridge || legacyBridges[segment.id] != nil
        }
        if !members.isEmpty {
            paragraphs.append(DisplayParagraph(segments: members, containsLegacySpeakerBridge: containsLegacyBridge,
                                               projectedSpeakerID: projectedSpeakerID))
        }
        paragraphs.removeAll { $0.text.isEmpty || !$0.segments.contains(where: \.hasReadableContent) }
        for index in paragraphs.indices {
            let paragraph = paragraphs[index], first = paragraph.captionSegment
            if let id = paragraph.projectedSpeakerID, let speakerIndex = readingSpeakerIndices[id],
               !session.speakers.contains(where: { $0.id == id }) {
                paragraphs[index].projectedSpeakerRecord = readingSpeakers[speakerIndex]
                paragraphs[index].projectedSpeakerIndex = speakerIndex
            }
            let presentation = self.speakerPresentation(for: first, in: session, speakerNames: names)
            // Each timestamp starts a displayed paragraph, so repeat its known name even
            // when an unresolved paragraph intervened. Unsupported names remain absent.
            paragraphs[index].showsSpeakerLabel = paragraph.projectedSpeakerID != nil || presentation.hasReadableParticipant
        }
        return paragraphs
    }

    /// Only values that affect reading ownership invalidate a cached projection. Capture
    /// meters, pending audio, timestamps, title and playback state do not participate.
    /// Arrays share the session's immutable value storage until a genuine edit arrives.
    struct ReadingInput: Equatable, Sendable {
        let sessionID: MeetingSessionID
        let ownership: MeetingProfileOwnership?
        let state: MeetingSessionState
        let endedAt: Date?
        let isComplete: Bool?
        let sidecar: MeetingResultSidecarReference?
        private let attempt: MeetingProcessingAttempt?
        private let labelsEnabled: Bool
        private let tracks: [MeetingAudioTrackID: MeetingAudioTrackKind]
        let speakers: [MeetingSessionSpeaker]
        let segments: [MeetingTranscriptSegment]
        let gaps: [MeetingTranscriptCoverageGap]?

        init(_ session: MeetingSession) {
            sessionID = session.id; ownership = session.profileOwnership
            state = session.state; endedAt = session.endedAt
            isComplete = session.transcriptIsComplete; sidecar = session.resultSidecarReference
            // The progress banner reads the stage directly. While this attempt runs,
            // stage changes alone cannot change its reading or enable legacy attribution.
            var latest = session.processingAttempts.last
            if session.state == .processing { latest?.stage = .pending }
            attempt = latest
            labelsEnabled = session.speakerLabelsEnabled != false
            tracks = Dictionary(session.audioTracks.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
            speakers = session.speakers
            segments = session.transcriptSegments; gaps = session.transcriptCoverageGaps
        }
    }

    /// Saved screens must not run the contextual attribution pass inside SwiftUI body.
    /// Keep the pure projection cancellable and join its worker before returning.
    static func readingParagraphs(for session: MeetingSession) async throws -> [DisplayParagraph] {
        let projection = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let segments = self.chronological(session.transcriptSegments.filter { !$0.isEcho })
            let paragraphs = self.displayParagraphs(for: segments, in: session)
            try Task.checkCancellation()
            return paragraphs
        }
        return try await withTaskCancellationHandler {
            let result = try await projection.value
            try Task.checkCancellation()
            return result
        } onCancel: { projection.cancel() }
    }
}
