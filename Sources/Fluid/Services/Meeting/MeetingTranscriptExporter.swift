import Foundation

/// Single source of truth for rendering a `MeetingSession` transcript as plain text, Markdown or JSON.
nonisolated enum MeetingTranscriptExporter {
    struct CoverageDetail: Equatable, Sendable {
        let trackID: MeetingAudioTrackID
        let kind: MeetingAudioTrackKind?
        let omittedSeconds: TimeInterval
        let intervalCount: Int
    }

    /// Recorded intervals excluded from transcription, without counting overlapping
    /// reasons twice. Missing capture time remains separate evidence.
    static func coverageDetails(in session: MeetingSession) -> [CoverageDetail] {
        let grouped = Dictionary(grouping: (session.transcriptCoverageGaps ?? []).filter {
            $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start
        }, by: \.trackID)
        let trackOrder = Dictionary(uniqueKeysWithValues: session.audioTracks.enumerated().map { ($0.element.id, $0.offset) })
        return grouped.keys.sorted {
            (trackOrder[$0] ?? Int.max, $0.uuidString) < (trackOrder[$1] ?? Int.max, $1.uuidString)
        }.compactMap { id in
            let ordered = (grouped[id] ?? []).sorted { ($0.start, $0.end) < ($1.start, $1.end) }
            var intervals: [(start: TimeInterval, end: TimeInterval)] = []
            for gap in ordered {
                if let last = intervals.last, gap.start <= last.end {
                    intervals[intervals.count - 1].end = max(last.end, gap.end)
                } else { intervals.append((gap.start, gap.end)) }
            }
            let seconds = intervals.reduce(0) { $0 + $1.end - $1.start }
            guard seconds.isFinite, seconds > 0 else { return nil }
            return CoverageDetail(trackID: id, kind: session.audioTracks.first(where: { $0.id == id })?.kind,
                                  omittedSeconds: seconds, intervalCount: intervals.count)
        }
    }

    static func coverageDescription(in session: MeetingSession,
                                    language: PichiInterfaceLanguage = .english,
                                    bundle: Bundle = .main) -> String? {
        let descriptions = self.coverageDetails(in: session).map { value in
            let key: String
            switch value.kind {
            case .microphone: key = "Microphone"
            case .applicationAudio: key = "Meeting audio"
            case nil: key = "Audio"
            }
            return AppLocalization.format("%@: %.1f s. Audio intervals: %lld.", language: language,
                bundle: bundle, arguments: [AppLocalization.text(key, language: language, bundle: bundle),
                                             value.omittedSeconds, Int64(value.intervalCount)])
        }
        return descriptions.isEmpty ? nil : descriptions.joined(separator: "\n")
    }
    /// The persisted alias stays user data. UI and text export resolve the owner marker
    /// with their chosen interface locale without rewriting a saved participant name.
    static func speakerDisplayName(_ speaker: MeetingSessionSpeaker,
                                   language: PichiInterfaceLanguage = .english,
                                   bundle: Bundle = .main) -> String {
        speaker.shownName(language: language, bundle: bundle)
    }

    /// Copy and export from the screen pass the interface language; the Local API, the
    /// command-line tool and summary inputs keep the stable English default.
    static func text(for session: MeetingSession, includeEchoes: Bool = false,
                     segmentIDs: Set<MeetingTranscriptSegmentID>? = nil,
                     language: PichiInterfaceLanguage = .english, bundle: Bundle = .main) -> String {
        let speakerNames = Dictionary(uniqueKeysWithValues: session.activeSpeakers.map { ($0.id, $0.displayName) })
        let segments = session.transcriptSegments
            .filter { includeEchoes || !$0.isEcho }
            .enumerated().sorted {
                ($0.element.start, $0.element.end, $0.offset) < ($1.element.start, $1.element.end, $1.offset)
            }.map(\.element)
        return self.displayParagraphs(for: segments, in: session).compactMap { paragraph in
            let selected = paragraph.segments.filter { segmentIDs?.contains($0.id) ?? true }
            guard let segment = selected.first else { return nil }
            var headingParagraph = paragraph
            // A selected excerpt stands on its own even when its full-session paragraph
            // would suppress a repeated participant heading.
            if segmentIDs != nil { headingParagraph.showsSpeakerLabel = true }
            let speaker = Self.captionLabel(for: headingParagraph, in: session, speakerNames: speakerNames,
                                            language: language, bundle: bundle)
            let heading = speaker.map { "\($0): " } ?? ""
            return "[\(Self.timestampText(segment.start.seconds))] \(heading)\(DisplayParagraph(segments: selected).text)"
        }.joined(separator: "\n\n")
    }

    static func markdown(for session: MeetingSession, includeEchoes: Bool = false,
                         language: PichiInterfaceLanguage = .english, bundle: Bundle = .main) -> String {
        var blocks = ["# \(Self.markdownHeading(session.title))"]
        // The user's own markdown, so it is not escaped.
        if let notes = session.notes { blocks += ["## \(AppLocalization.text("Notes", language: language, bundle: bundle))", notes] }
        blocks.append(self.transcriptSection(for: session, includeEchoes: includeEchoes, language: language, bundle: bundle))
        return blocks.joined(separator: "\n\n") + "\n"
    }

    static func transcriptSection(for session: MeetingSession, includeEchoes: Bool = false,
                                  language: PichiInterfaceLanguage = .english, bundle: Bundle = .main) -> String {
        let speakerNames = Dictionary(uniqueKeysWithValues: session.activeSpeakers.map { ($0.id, $0.displayName) })
        let segments = session.transcriptSegments
            .filter { includeEchoes || !$0.isEcho }
            .enumerated().sorted {
                ($0.element.start, $0.element.end, $0.offset) < ($1.element.start, $1.element.end, $1.offset)
            }.map(\.element)
        var blocks = ["## \(AppLocalization.text("Transcript", language: language, bundle: bundle))"]
        for paragraph in self.displayParagraphs(for: segments, in: session) {
            let speaker = Self.captionLabel(for: paragraph, in: session, speakerNames: speakerNames,
                                            language: language, bundle: bundle)
                .map(Self.markdownHeading)
            let heading = speaker.map { " \($0)" } ?? ""
            blocks.append("### [\(Self.timestampText(paragraph.firstSegment.start.seconds))]\(heading)")
            blocks.append(Self.escapeMarkdown(paragraph.text))
        }
        return blocks.joined(separator: "\n\n")
    }

    private static func markdownHeading(_ text: String) -> String {
        self.escapeMarkdown(text.components(separatedBy: .newlines).joined(separator: " "))
    }

    private static func escapeMarkdown(_ text: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(text.utf8.count)
        for character in text {
            if "\\`*_{}[]<>()#+-.!|>".contains(character) {
                escaped.append("\\")
            }
            escaped.append(character)
        }
        return escaped
    }

    /// Single resolver for the label shown next to a segment, shared by text export and
    /// `MeetingTranscriptionView` so the transcript and the UI never disagree on what a segment
    /// is called. `attributionState` (when present) is authoritative; its absence means the
    /// segment predates the state and falls back to inferring from `speakerID`/`overlap`.
    static func speakerLabel(
        for segment: MeetingTranscriptSegment,
        in session: MeetingSession,
        speakerNames: [SessionSpeakerID: String],
        // Stable fallback for exports and summary fingerprints; UI passes its locale explicitly.
        language: PichiInterfaceLanguage = .english,
        bundle: Bundle = .main
    ) -> String {
        self.speakerLabel(for: self.speakerLabelValue(for: segment, in: session, speakerNames: speakerNames),
                          language: language, bundle: bundle)
    }

    /// A live reading label is created only from already protected product segments.
    /// Reuses the history readable-turn identity and exactly the same attribution label resolver.
    static func speakerPresentation(
        for segment: MeetingTranscriptSegment, in session: MeetingSession,
        speakerNames: [SessionSpeakerID: String]? = nil
    ) -> MeetingSpeakerPresentation {
        let names = speakerNames ?? Dictionary(uniqueKeysWithValues: session.activeSpeakers.map { ($0.id, $0.displayName) })
        let label = self.speakerLabelValue(for: segment, in: session, speakerNames: names)
        let participantID = self.readingParticipantID(segment.speakerID, label: label, in: session)
        return MeetingSpeakerPresentation(
            identity: self.paragraphIdentity(for: segment, legacySpeakerID: nil, in: session, speakerNames: names),
            label: label, participantID: participantID,
            participantIndex: participantID.flatMap { id in session.speakers.firstIndex { $0.id == id } })
    }

    /// A displayed paragraph can begin with an unresolved fragment or a merged alias.
    /// Its styling and actions use the same resolved reading owner as the full-session map.
    static func speakerPresentation(
        for paragraph: DisplayParagraph, in session: MeetingSession,
        speakerNames: [SessionSpeakerID: String]
    ) -> MeetingSpeakerPresentation {
        let first = paragraph.captionSegment
        let projected = paragraph.projectedSpeakerID
        if let speaker = paragraph.projectedSpeakerRecord {
            return MeetingSpeakerPresentation(identity: "\(speaker.id.uuidString)|assigned",
                label: .estimated(.init(displayName: speaker.displayName, isLocalUser: speaker.isLocalUser,
                    usesCustomDisplayName: speaker.usesCustomDisplayName,
                    isProvisional: speaker.identityIsProvisional == true)),
                participantID: speaker.id, participantIndex: paragraph.projectedSpeakerIndex)
        }
        let label = projected.flatMap { self.speakerName($0, in: session, speakerNames: speakerNames) }
            .map(MeetingSpeakerPresentation.Label.estimated)
            ?? self.speakerLabelValue(for: first, in: session, speakerNames: speakerNames)
        let participantID = self.readingParticipantID(projected ?? first.speakerID, label: label, in: session)
        return MeetingSpeakerPresentation(
            identity: self.paragraphIdentity(for: first, legacySpeakerID: projected, in: session, speakerNames: speakerNames),
            label: label, participantID: participantID,
            participantIndex: participantID.flatMap { id in session.speakers.firstIndex { $0.id == id } })
    }

    /// One contextual reading pass per session or bounded live batch. Original members remain
    /// untouched; every consumer uses the same projected owner without a per-word full scan.
    static func speakerPresentations(in session: MeetingSession,
                                     segments: [MeetingTranscriptSegment]? = nil,
                                     language: PichiInterfaceLanguage = AppLocalization.language)
        -> [MeetingTranscriptSegmentID: MeetingSpeakerPresentation] {
        var context = session
        if let segments { context.transcriptSegments = segments }
        let ordered = context.transcriptSegments.enumerated().filter { !$0.element.isEcho }.sorted {
            ($0.element.start, $0.element.end, $0.offset) < ($1.element.start, $1.element.end, $1.offset)
        }.map(\.element)
        let names = Dictionary(context.activeSpeakers.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        var result: [MeetingTranscriptSegmentID: MeetingSpeakerPresentation] = [:]
        for paragraph in self.displayParagraphs(for: ordered, in: context, language: language) {
            let presentation = self.speakerPresentation(for: paragraph, in: context, speakerNames: names)
            for member in paragraph.segments { result[member.id] = presentation }
        }
        return result
    }

    private static func readingParticipantID(_ id: SessionSpeakerID?, label: MeetingSpeakerPresentation.Label,
                                            in session: MeetingSession) -> SessionSpeakerID? {
        switch label {
        case .identified, .estimated, .interrupting:
            return self.resolvedSpeakerID(id, in: session, activeSpeakerIDs: Set(session.activeSpeakers.map(\.id)))
        case .unknown, .candidates: return nil
        }
    }

    static func speakerLabel(
        for presentation: MeetingSpeakerPresentation,
        language: PichiInterfaceLanguage = .english, bundle: Bundle = .main
    ) -> String {
        self.speakerLabel(for: presentation.label, language: language, bundle: bundle)
    }

    /// Product captions require an actual readable participant. The detailed label resolver
    /// remains available to evidence/correction tools without leaking its uncertainty labels
    /// into live/history UI or plain transcript export.
    static func captionLabel(
        for presentation: MeetingSpeakerPresentation,
        language: PichiInterfaceLanguage = .english, bundle: Bundle = .main
    ) -> String? {
        guard presentation.hasReadableParticipant else { return nil }
        return self.speakerLabel(for: presentation, language: language, bundle: bundle)
    }

    static func speakerLabel(
        for label: MeetingSpeakerPresentation.Label,
        language: PichiInterfaceLanguage, bundle: Bundle
    ) -> String {
        func name(_ value: MeetingSpeakerPresentation.Name) -> String {
            value.isLocalUser && value.usesCustomDisplayName != true
                ? AppLocalization.text("You", language: language, bundle: bundle) : value.displayName
        }
        switch label {
        case .unknown:
            return AppLocalization.text("Unknown speaker", language: language, bundle: bundle)
        case let .identified(value), let .estimated(value):
            // Legacy uncertainty remains in the presentation/evidence value. Product
            // captions and readable exports use the participant's unqualified name.
            return name(value)
        case let .interrupting(value, _): return name(value)
        case .candidates: return AppLocalization.text("Unknown speaker", language: language, bundle: bundle)
        }
    }

    static func speakerLabelValue(
        for segment: MeetingTranscriptSegment, in session: MeetingSession,
        speakerNames: [SessionSpeakerID: String]
    ) -> MeetingSpeakerPresentation.Label {
        func name(_ speakerID: SessionSpeakerID?) -> MeetingSpeakerPresentation.Name? {
            self.speakerName(speakerID, in: session, speakerNames: speakerNames)
        }
        if segment.isUserSpeakerAssigned != true, let speakerID = segment.speakerID,
           let speaker = session.activeSpeakers.first(where: {
               $0.id == self.resolvedAliasID(speakerID, in: session)
           }), speaker.identityIsProvisional != nil,
           let value = name(speakerID) {
            if speaker.identityIsProvisional == true {
                return .estimated(.init(displayName: value.displayName, isLocalUser: false,
                    usesCustomDisplayName: value.usesCustomDisplayName, isProvisional: true))
            }
            if segment.speakerIdentityIsProvisional == true {
                return segment.speakerAttribution?.rule.isHeuristic == true ? .estimated(value) : .identified(value)
            }
        }
        if segment.attributionState != .timingUncertain, let attribution = segment.speakerAttribution,
           attribution.selectedSpeakerID == segment.speakerID {
            if let selectedName = name(segment.speakerID) {
                if !attribution.background.isEmpty {
                    return .interrupting(selectedName, background: attribution.background.map { name($0.speakerID) })
                }
                return attribution.rule.isHeuristic ? .estimated(selectedName) : .identified(selectedName)
            }
            if attribution.candidates.count > 1 {
                let relation: MeetingSpeakerPresentation.CandidateRelation
                switch attribution.relation {
                case .simultaneous: relation = .simultaneous
                case .conflict: relation = .conflict
                default: relation = .several
                }
                return .candidates(attribution.candidates.map { name($0.speakerID) }, relation: relation)
            }
        }
        if segment.speakerAttribution == nil, segment.speakerAttributionInference != nil,
           segment.attributionState == nil || segment.attributionState == .assigned,
           let value = name(segment.speakerID) {
            return .estimated(value)
        }
        guard let state = segment.attributionState else {
            return name(segment.speakerID).map { .identified($0) } ?? .unknown
        }
        switch state {
        case .assigned: return name(segment.speakerID).map { .identified($0) } ?? .unknown
        case .overlappingSpeakers: return .candidates([], relation: .several)
        case .unassigned, .timingUncertain: return .unknown
        }
    }

    static func speakerName(_ speakerID: SessionSpeakerID?, in session: MeetingSession,
                                    speakerNames: [SessionSpeakerID: String]) -> MeetingSpeakerPresentation.Name? {
        guard let speakerID else { return nil }
        let resolvedID = self.resolvedAliasID(speakerID, in: session)
        if let owner = session.activeSpeakers.first(where: { $0.id == resolvedID && $0.isLocalUser }) {
            return .init(displayName: owner.displayName, isLocalUser: true,
                usesCustomDisplayName: owner.usesCustomDisplayName)
        }
        return speakerNames[resolvedID].map { .init(displayName: $0, isLocalUser: false) }
    }

    /// Presentation grouping key: labels alone are insufficient because two distinct speakers can
    /// legitimately share a display name. The semantic attribution state keeps adjacent nil-speaker
    /// rows such as overlap and timing uncertainty from collapsing into one visual run.
    static func speakerLabelIdentity(
        for segment: MeetingTranscriptSegment,
        in session: MeetingSession,
        speakerNames: [SessionSpeakerID: String]
    ) -> String {
        let label = self.speakerLabel(for: segment, in: session, speakerNames: speakerNames)
        return [
            segment.speakerID?.uuidString ?? "nil",
            segment.attributionState?.rawValue ?? "legacy",
            segment.overlap.rawValue,
            label,
            segment.speakerAttribution?.policyFingerprint ?? "legacy-policy",
            segment.speakerAttribution?.rule.rawValue ?? "legacy-rule",
            segment.speakerAttribution?.candidates.map { "\($0.token.analysisEpochID):\($0.token.label)" }.joined(separator: ",") ?? "",
        ].joined(separator: "|")
    }

    static func json(for session: MeetingSession) throws -> Data {
        let speakers = session.activeSpeakers.map {
            ExportedSpeaker(id: $0.id, displayName: $0.displayName, isLocalUser: $0.isLocalUser,
                usesCustomDisplayName: $0.usesCustomDisplayName, identityIsProvisional: $0.identityIsProvisional)
        }
        let activeSpeakerIDs = Set(speakers.map(\.id))
        let segments = session.transcriptSegments
            .sorted { $0.start.seconds < $1.start.seconds }
            .map {
                ExportedSegment(
                    id: $0.id,
                    startSeconds: $0.start.seconds,
                    endSeconds: $0.end.seconds,
                    speakerID: Self.resolvedSpeakerID(
                        $0.speakerID,
                        in: session,
                        activeSpeakerIDs: activeSpeakerIDs
                    ),
                    text: $0.text,
                    isUserTextEdited: $0.isUserTextEdited,
                    isUserSpeakerAssigned: $0.isUserSpeakerAssigned,
                    speakerIdentityIsProvisional: $0.speakerIdentityIsProvisional,
                    revision: $0.revision,
                    status: $0.status.rawValue,
                    overlap: $0.overlap.rawValue,
                    completeness: $0.completeness.rawValue,
                    isLikelyEcho: $0.isEcho,
                    attributionState: $0.attributionState?.rawValue,
                    speakerAttributionInference: $0.speakerAttributionInference,
                    nativePrecision: $0.nativePrecision,
                    nativeUnitID: $0.nativeUnitID,
                    nativeSpeakerAssignment: $0.nativeSpeakerAssignment,
                    nativeTiming: $0.nativeTiming,
                    nativeWordTimingProvenance: $0.nativeWordTimingProvenance,
                    speakerAttribution: $0.speakerAttribution.map { attribution in
                        ExportedSpeakerAttribution(
                            unitID: attribution.unitID, rawAssignment: attribution.rawAssignment,
                            selectedToken: attribution.selectedToken,
                            selectedSpeakerID: Self.resolvedSpeakerID(attribution.selectedSpeakerID, in: session, activeSpeakerIDs: activeSpeakerIDs),
                            candidates: attribution.candidates.map { .init(token: $0.token,
                                speakerID: Self.resolvedSpeakerID($0.speakerID, in: session, activeSpeakerIDs: activeSpeakerIDs)) },
                            background: attribution.background.map { .init(token: $0.token,
                                speakerID: Self.resolvedSpeakerID($0.speakerID, in: session, activeSpeakerIDs: activeSpeakerIDs)) },
                            relation: attribution.relation, rule: attribution.rule,
                            policyVersion: attribution.policyVersion, policyFingerprint: attribution.policyFingerprint)
                    }
                )
            }
        let document = ExportedTranscript(
            schemaVersion: 2,
            title: session.displayTitle,
            languageCode: session.languageCode,
            startedAt: session.startedAt,
            endedAt: session.endedAt,
            durationSeconds: session.duration,
            mode: session.mode.rawValue,
            applicationDisplayName: session.capturedApplication?.displayName,
            applicationAudioScope: session.mode == .onlineCall ? session.effectiveApplicationAudioScope : nil,
            notes: session.notes,
            speakers: speakers,
            segments: segments
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(document)
    }

    /// Eligibility follows the recording's frozen publication policy, independently of
    /// settings for future recordings. An unprotected archive cannot acquire a privacy
    /// declaration merely because its export omits the original-text field.
    static func canExportProtectedTranscript(_ session: MeetingSession) -> Bool {
        session.state == .completed && session.piiRedactionEnabled == true
            && session.transcriptSegments.allSatisfy { $0.originalText == nil }
    }

    enum PortableExportError: LocalizedError {
        case protectedTranscriptRequired, invalidTranscript, limitExceeded

        var errorDescription: String? {
            switch self {
            case .protectedTranscriptRequired:
                return AppLocalization.text("A protected transcript export requires a completed meeting captured with sensitive data redaction enabled.")
            case .invalidTranscript:
                return AppLocalization.text("This meeting cannot be exported in the portable transcript format.")
            case .limitExceeded:
                return AppLocalization.text("This transcript exceeds the portable export limits.")
            }
        }
    }

    /// Portable handoff uses an explicit allowlist instead of the canonical evidence
    /// export. No audio, paths, original text, identity suggestions or inference evidence
    /// can enter this schema. Its turns are the same reading projection as the saved UI.
    static func protectedTranscriptJSON(for session: MeetingSession) throws -> Data {
        try Task.checkCancellation()
        guard canExportProtectedTranscript(session) else { throw PortableExportError.protectedTranscriptRequired }
        let maximumBytes = 750_000
        let maximumTextUnits = 100_000
        let durationSeconds = session.duration
        let title = session.titleForProcessing(session.displayTitle)
        guard title.utf16.count <= 200, session.languageCode.utf16.count <= 35,
              session.activeSpeakers.allSatisfy({ $0.displayName.utf16.count <= 200 })
        else { throw PortableExportError.limitExceeded }
        guard session.startedAt.timeIntervalSince1970.isFinite,
              session.endedAt?.timeIntervalSince1970.isFinite != false,
              durationSeconds.isFinite, durationSeconds >= 0,
              Set(session.speakers.map(\.id)).count == session.speakers.count,
              Set(session.transcriptSegments.map(\.id)).count == session.transcriptSegments.count
        else { throw PortableExportError.invalidTranscript }

        var textUnits = 0
        for segment in session.transcriptSegments where !segment.isEcho {
            guard segment.status == .final, segment.start.timescale > 0, segment.end.timescale > 0,
                  segment.start.seconds.isFinite, segment.end.seconds.isFinite,
                  segment.start.seconds >= 0, segment.end.seconds >= segment.start.seconds
            else { throw PortableExportError.invalidTranscript }
            textUnits += segment.text.utf16.count
            guard textUnits <= maximumTextUnits else { throw PortableExportError.limitExceeded }
        }
        let ordered = session.transcriptSegments.enumerated().filter { !$0.element.isEcho }.sorted {
            ($0.element.start, $0.element.end, $0.offset) < ($1.element.start, $1.element.end, $1.offset)
        }.map(\.element)
        try Task.checkCancellation()
        let paragraphs = displayParagraphs(for: ordered, in: session)
        try Task.checkCancellation()
        guard paragraphs.count <= 10_000 else { throw PortableExportError.limitExceeded }
        let presentations = speakerPresentations(in: session)
        textUnits = 0
        let segments = try paragraphs.map { paragraph in
            textUnits += paragraph.text.utf16.count
            guard textUnits <= maximumTextUnits else { throw PortableExportError.limitExceeded }
            // Group envelopes use actual member bounds. A paragraph is not a native word
            // or utterance unit, so native precision, timing and unit IDs are all omitted.
            return PortableTranscript.Segment(
                id: paragraph.id,
                startSeconds: paragraph.segments.map { $0.start.seconds }.min()!,
                endSeconds: paragraph.segments.map { $0.end.seconds }.max()!,
                speakerID: presentations[paragraph.id]?.participantID,
                text: paragraph.text)
        }
        let usedParticipantIDs = Set(segments.compactMap(\.speakerID))
        var exportSpeakers = session.readableSpeakers.filter {
            usedParticipantIDs.contains($0.id) || $0.identityIsProvisional != true
                || $0.diarizationClusterID != nil || $0.usesCustomDisplayName == true || $0.isLocalUser
        }
        var exportedIDs = Set(exportSpeakers.map(\.id))
        for paragraph in paragraphs {
            if let speaker = paragraph.projectedSpeakerRecord, exportedIDs.insert(speaker.id).inserted {
                exportSpeakers.append(speaker)
            }
        }
        let document = PortableTranscript(
            sessionID: session.id, title: title, languageCode: session.languageCode,
            startedAt: session.startedAt, endedAt: session.endedAt, durationSeconds: durationSeconds,
            speakers: exportSpeakers.map {
                .init(id: $0.id, displayName: $0.displayName, isLocalUser: $0.isLocalUser,
                    identityIsProvisional: $0.identityIsProvisional)
            }, segments: segments)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(document)
        try Task.checkCancellation()
        guard data.count <= maximumBytes else { throw PortableExportError.limitExceeded }
        return data
    }

    /// Like readingParagraphs, sharing must not run contextual attribution on the UI
    /// actor. Join the worker on cancellation before any share file is staged.
    static func protectedTranscriptJSONForSharing(for session: MeetingSession) async throws -> Data {
        try Task.checkCancellation()
        let export = Task.detached(priority: .userInitiated) {
            try protectedTranscriptJSON(for: session)
        }
        return try await withTaskCancellationHandler {
            let result = try await export.value
            try Task.checkCancellation()
            return result
        } onCancel: { export.cancel() }
    }

    /// A segment can still reference a merged speaker. Resolve its alias chain so JSON export
    /// never references a speaker absent from the exported `speakers` array.
    static func resolvedSpeakerID(
        _ speakerID: SessionSpeakerID?,
        in session: MeetingSession,
        activeSpeakerIDs: Set<SessionSpeakerID>
    ) -> SessionSpeakerID? {
        guard let resolvedID = speakerID.map({ Self.resolvedAliasID($0, in: session) }) else { return nil }
        return activeSpeakerIDs.contains(resolvedID) ? resolvedID : nil
    }

    static func resolvedAliasID(_ speakerID: SessionSpeakerID, in session: MeetingSession) -> SessionSpeakerID {
        var resolvedID = speakerID
        var hops = 0
        while let alias = session.speakers.first(where: { $0.id == resolvedID })?.mergedIntoSpeakerID, hops < session.speakers.count {
            resolvedID = alias
            hops += 1
        }
        return resolvedID
    }

    static func timestampText(_ seconds: TimeInterval) -> String {
        self.durationText(seconds, padMinutes: true)
    }

    /// Transcript timestamps and mobile timers start at 00:00, compact controls at 0:00.
    /// Both show the same whole seconds, even before the player knows the duration.
    static func durationText(_ duration: TimeInterval, padMinutes: Bool = false) -> String {
        let total = max(0, Int(exactly: duration.rounded(.down)) ?? 0)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        func pair(_ value: Int) -> String { value < 10 ? "0\(value)" : String(value) }
        let seconds = pair(total % 60)
        if hours > 0 {
            return "\(hours):\(pair(minutes)):\(seconds)"
        }
        return "\(padMinutes ? pair(minutes) : String(minutes)):\(seconds)"
    }
}

private struct ExportedSpeaker: Codable {
    var id: SessionSpeakerID
    var displayName: String
    var isLocalUser: Bool
    var usesCustomDisplayName: Bool?
    var identityIsProvisional: Bool?
}

/// A separate DTO is necessary because the full JSON export intentionally preserves
/// canonical evidence that must never be handed to a transcript-only importer.
nonisolated private struct PortableTranscript: Encodable {
    let format = "pichi-voice-transcript"
    let schemaVersion = 1
    let sessionID: UUID
    let title: String
    let languageCode: String
    let startedAt: Date
    let endedAt: Date?
    let durationSeconds: TimeInterval
    let speakers: [Speaker]
    let segments: [Segment]
    let privacy = Privacy()

    struct Speaker: Encodable {
        let id: UUID
        let displayName: String
        let isLocalUser: Bool
        let identityIsProvisional: Bool?
    }

    struct Segment: Encodable {
        let id: UUID
        let startSeconds: TimeInterval
        let endSeconds: TimeInterval
        let speakerID: UUID?
        let text: String
    }

    struct Privacy: Encodable {
        let transcriptPIIRedacted = true
        let includesAudio = false
        let metadataMayContainPersonalData = true
    }
}

private struct ExportedSegment: Codable {
    var id: MeetingTranscriptSegmentID
    var startSeconds: TimeInterval
    var endSeconds: TimeInterval
    var speakerID: SessionSpeakerID?
    var text: String
    var isUserTextEdited: Bool?
    var isUserSpeakerAssigned: Bool?
    var speakerIdentityIsProvisional: Bool?
    var revision: Int
    var status: String
    var overlap: String
    var completeness: String
    var isLikelyEcho: Bool
    var attributionState: String?
    var speakerAttributionInference: MeetingSpeakerAttributionInference?
    var nativePrecision: MeetingTextUnitPrecision?
    var nativeUnitID: String?
    var nativeSpeakerAssignment: MeetingBackendSpeakerAssignment?
    var nativeTiming: MeetingTranscriptNativeTiming?
    var nativeWordTimingProvenance: ASRWordTimingProvenance?
    var speakerAttribution: ExportedSpeakerAttribution?
}

private struct ExportedSpeakerAttribution: Codable {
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
}

private struct ExportedTranscript: Codable {
    var schemaVersion: Int
    var title: String
    var languageCode: String
    var startedAt: Date
    var endedAt: Date?
    var durationSeconds: TimeInterval
    var mode: String
    var applicationDisplayName: String?
    var applicationAudioScope: MeetingApplicationAudioScope?
    var notes: String?
    var speakers: [ExportedSpeaker]
    var segments: [ExportedSegment]
}
