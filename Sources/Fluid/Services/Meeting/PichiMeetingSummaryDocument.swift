import CryptoKit
import Foundation

// Pichi's public-runtime summary path is independent of Fluid Intelligence.
nonisolated struct PichiMeetingSummaryEvidence: Codable, Hashable, Sendable {
    let segmentID: UUID
    @ReadableText var quote: String
}

/// A safe, machine-readable rejection reason. Never include private source text in
/// diagnostics or repair instructions; the same immutable input supplies evidence.
nonisolated enum PichiMeetingSummaryValidationIssue: Error, LocalizedError, Equatable {
    case unknownSource, nonliteralQuote, unsupportedOwner, unsupportedDeadline

    var errorDescription: String? { PichiMeetingSummaryError.invalidEvidence.errorDescription }

    var repairInstruction: String {
        switch self {
        case .unknownSource:
            "A citation used an unknown source. Select only a numeric sourceIndex from the supplied source catalog."
        case .nonliteralQuote:
            "A citation quote was not an exact substring of its cited segment. Copy a SHORT contiguous excerpt literally from that segment. Keep its spelling, word order, punctuation and grammatical mistakes unchanged. Never repair or paraphrase source speech inside a quote."
        case .unsupportedOwner:
            "An action owner was not present in its cited source speaker or speech. Copy an explicitly stated name literally, or use null when unspecified."
        case .unsupportedDeadline:
            "An action deadline was not present in its cited source speech. Copy an explicitly stated deadline literally, including prepositions and grammatical case, or use null when unspecified."
        }
    }
}

/// Task lifecycle and urgency are output data, independent of any model or UI language.
nonisolated enum PichiMeetingSummaryActionStatus: String, Codable, CaseIterable, Sendable {
    case requested, proposed, agreed, completed, cancelled

    func text(language: PichiInterfaceLanguage = AppLocalization.language, bundle: Bundle = .main) -> String {
        switch self {
        case .requested: AppLocalization.text("Requested", language: language, bundle: bundle)
        case .proposed: AppLocalization.text("Proposed", language: language, bundle: bundle)
        case .agreed: AppLocalization.text("Agreed", language: language, bundle: bundle)
        case .completed: AppLocalization.text("task.status.completed", language: language, bundle: bundle, defaultValue: "Completed")
        case .cancelled: AppLocalization.text("Cancelled", language: language, bundle: bundle)
        }
    }
}

nonisolated enum PichiMeetingSummaryActionUrgency: String, Codable, CaseIterable, Sendable {
    case urgent, normal, unspecified

    /// Nothing for an urgency the meeting did not state: a summary does not repeat that on every task.
    func text(language: PichiInterfaceLanguage = AppLocalization.language, bundle: Bundle = .main) -> String? {
        switch self {
        case .urgent: AppLocalization.text("Urgent", language: language, bundle: bundle)
        case .normal: AppLocalization.text("Not urgent", language: language, bundle: bundle)
        case .unspecified: nil
        }
    }
}

nonisolated struct PichiMeetingSummaryItem: Codable, Equatable, Sendable {
    let text: String
    var evidence: [PichiMeetingSummaryEvidence]
    var owner: String? = nil
    var deadline: String? = nil
    var superseded: Bool? = nil
    var resolved: Bool? = nil
    // Optional only for saved legacy documents. New structured actions supply all
    // three fields; the existing text remains the task's description/essence.
    var title: String? = nil
    var status: PichiMeetingSummaryActionStatus? = nil
    var urgency: PichiMeetingSummaryActionUrgency? = nil

    var hasActionMetadata: Bool { self.title != nil || self.status != nil || self.urgency != nil }

    var readable: Self {
        Self(text: UnknownLetters.read(self.text), evidence: self.evidence, owner: self.owner.map { UnknownLetters.read($0) },
             deadline: self.deadline.map { UnknownLetters.read($0) }, superseded: self.superseded, resolved: self.resolved,
             title: self.title.map { UnknownLetters.read($0) }, status: self.status, urgency: self.urgency)
    }
}

nonisolated struct PichiMeetingSummaryDocument: Codable, Equatable, Sendable {
    var summary: [PichiMeetingSummaryItem]
    var decisions: [PichiMeetingSummaryItem]
    var actions: [PichiMeetingSummaryItem]
    var openQuestions: [PichiMeetingSummaryItem]
    var changes: [PichiMeetingSummaryItem]? = nil
    var answers: [PichiMeetingSummaryItem]? = nil

    var allItems: [PichiMeetingSummaryItem] { self.summary + self.decisions + self.actions + self.openQuestions + (self.changes ?? []) + (self.answers ?? []) }

    func validated(against turns: [PichiMeetingSummaryTurn]) throws -> Self {
        guard !self.summary.isEmpty, self.allItems.count <= 30_000 else { throw PichiMeetingSummaryError.invalidOutput }
        guard (self.summary + self.decisions + self.openQuestions + (self.changes ?? []) + (self.answers ?? [])).allSatisfy({ $0.owner == nil && $0.deadline == nil && !$0.hasActionMetadata }),
              (self.summary + self.decisions + self.actions + (self.changes ?? []) + (self.answers ?? [])).allSatisfy({ $0.resolved != true }),
              self.openQuestions.allSatisfy({ $0.superseded != true })
        else { throw PichiMeetingSummaryError.invalidOutput }
        for action in self.actions where action.hasActionMetadata {
            guard let title = action.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  title.count <= 160, title.rangeOfCharacter(from: .newlines) == nil,
                  action.status != nil, action.urgency != nil
            else { throw PichiMeetingSummaryError.invalidOutput }
        }
        let sources = Dictionary(grouping: turns, by: \.id)
        for item in self.allItems {
            guard !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  item.text.count <= 2000, (1...16).contains(item.evidence.count)
            else { throw PichiMeetingSummaryError.invalidOutput }
            var citedSpeech: [String] = []
            var citedSpeakers: [String] = []
            for evidence in item.evidence {
                let quote = PichiMeetingSummaryInput.normalized(evidence.quote)
                guard let candidates = sources[evidence.segmentID] else { throw PichiMeetingSummaryValidationIssue.unknownSource }
                guard !quote.isEmpty, quote.count <= 500,
                      let source = candidates.first(where: {
                          let speech = PichiMeetingSummaryInput.normalized($0.text)
                          return speech.contains(quote) || speech.contains(PichiMeetingSummaryInput.normalized(evidence.$quote.saved))
                      })
                else { throw PichiMeetingSummaryValidationIssue.nonliteralQuote }
                citedSpeech += [evidence.quote, evidence.$quote.saved]
                citedSpeakers.append(source.speaker)
            }
            // Keep owners and dates verbatim. Do not accept a model-invented attribution/date.
            // A value elsewhere in the original turn is not evidence for the
            // selected excerpt. Keep each excerpt separate so a field cannot be
            // assembled across citation boundaries. Speaker labels can support
            // names, but cannot supply a task's deadline.
            for (value, issue, choices) in [(item.owner, PichiMeetingSummaryValidationIssue.unsupportedOwner, citedSpeech + citedSpeakers),
                                            (item.deadline, PichiMeetingSummaryValidationIssue.unsupportedDeadline, citedSpeech)] {
                guard Self.isStated(value, in: choices) else { throw issue }
            }
        }
        return self
    }

    func restoringLiteralQuotes(in sources: [PichiMeetingSummaryTurn]) -> Self {
        guard self.allItems.contains(where: { $0.evidence.contains { $0.quote != $0.$quote.saved } }) else { return self }
        let byID = Dictionary(grouping: sources, by: \.id)
        func restore(_ items: [PichiMeetingSummaryItem]) -> [PichiMeetingSummaryItem] {
            items.map { item in
                var result = item
                for (index, evidence) in item.evidence.enumerated() {
                    let saved = evidence.$quote.saved
                    guard evidence.quote != saved, byID[evidence.segmentID]?.contains(where: { $0.text.contains(saved) }) == true else { continue }
                    result.evidence[index].$quote = ReadableText(wrappedValue: saved)
                }
                return result
            }
        }
        return Self(summary: restore(self.summary), decisions: restore(self.decisions), actions: restore(self.actions),
                    openQuestions: restore(self.openQuestions), changes: self.changes.map(restore), answers: self.answers.map(restore))
    }

    /// What the summary took from the transcript word for word can hold the same mark.
    var readable: Self {
        func read(_ items: [PichiMeetingSummaryItem]) -> [PichiMeetingSummaryItem] { items.map(\.readable) }
        return Self(summary: read(self.summary), decisions: read(self.decisions), actions: read(self.actions),
                    openQuestions: read(self.openQuestions), changes: self.changes.map(read), answers: self.answers.map(read))
    }

    private static func isStated(_ value: String?, in choices: [String]) -> Bool {
        guard let value else { return true }
        return !value.isEmpty && value.count <= 200 && choices.contains { $0.localizedCaseInsensitiveContains(value) }
    }

    /// Tasks whose owner or deadline is not in their cited speech keep the task and lose that field.
    private func clearingUnstatedAttribution(_ turns: [PichiMeetingSummaryTurn]) -> Self {
        let speakers = Dictionary(grouping: turns, by: \.id).mapValues { $0.map(\.speaker) }
        var document = self
        document.actions = self.actions.map { action in
            var action = action
            let speech = action.evidence.map(\.quote)
            if !Self.isStated(action.owner, in: speech + action.evidence.flatMap { speakers[$0.segmentID] ?? [] }) { action.owner = nil }
            if !Self.isStated(action.deadline, in: speech) { action.deadline = nil }
            return action
        }
        return document
    }

    static func decode(_ response: String, turns: [PichiMeetingSummaryTurn], recapOnly: Bool = false,
                       clearingUnstatedAttribution: Bool = false) throws -> Self {
        let json = self.unfenced(response)
        guard let data = json.data(using: .utf8), data.count <= 200_000,
              var document = try? JSONDecoder().decode(Self.self, from: data)
        else { throw PichiMeetingSummaryError.invalidOutput }
        if clearingUnstatedAttribution { document = document.clearingUnstatedAttribution(turns) }
        // Reduction cannot introduce or replace the separately preserved ledgers,
        // even when a compatible endpoint ignores its structured-output schema.
        guard !recapOnly || ((1...8).contains(document.summary.count)
            && [document.decisions, document.actions, document.openQuestions, document.changes ?? [], document.answers ?? []].allSatisfy(\.isEmpty))
        else { throw PichiMeetingSummaryError.invalidOutput }
        guard document.allItems.count <= 100, document.allItems.allSatisfy({ $0.superseded != true && $0.resolved != true }),
              document.actions.allSatisfy({ $0.title != nil && $0.status != nil && $0.urgency != nil })
        else { throw PichiMeetingSummaryError.invalidOutput }
        return try document.validated(against: turns)
    }

    static func unfenced(_ response: String) -> String {
        var json = response.trimmingCharacters(in: .whitespacesAndNewlines)
        if json.hasPrefix("```"), json.hasSuffix("```") {
            let lines = json.components(separatedBy: "\n")
            json = lines.dropFirst().dropLast().joined(separator: "\n")
        }
        return json
    }

    static func unique(_ items: [PichiMeetingSummaryItem], preserveOccurrences: Bool = false) -> [PichiMeetingSummaryItem] {
        var seen = Set<String>()
        return items.filter { item in
            var key = PichiMeetingSummaryInput.normalized(item.text).lowercased()
                + "|" + (item.owner ?? "") + "|" + (item.deadline ?? "")
                + "|" + (item.title ?? "") + "|" + (item.status?.rawValue ?? "") + "|" + (item.urgency?.rawValue ?? "")
            if preserveOccurrences { key += "|" + item.evidence.map { $0.segmentID.uuidString }.sorted().joined(separator: ",") }
            return seen.insert(key).inserted
        }
    }
}

nonisolated struct PichiMeetingSummaryTurn: Codable, Equatable, Sendable {
    let id: UUID
    let seconds: TimeInterval
    let speaker: String
    let text: String
}

/// Compact request citations avoid asking small models to retype private quotes
/// or UUIDs. The immutable catalog resolves a choice before strict validation.
nonisolated struct PichiMeetingSummarySource: Codable, Sendable {
    let sourceIndex: Int
    let id: UUID
    let seconds: TimeInterval
    let speaker: String
    let text: String

    var evidence: PichiMeetingSummaryEvidence { .init(segmentID: self.id, quote: self.text) }
}

nonisolated enum PichiMeetingSummaryInput {
    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func turns(for session: MeetingSession) -> [PichiMeetingSummaryTurn] {
        // Summary input is canonical data. UI language must not change its fingerprint.
        let presentations = MeetingTranscriptExporter.speakerPresentations(in: session, language: .english)
        return session.transcriptSegments.filter { $0.status == .final && !$0.isEcho && !normalized($0.text).isEmpty }
            .sorted { $0.start < $1.start }
            .map { segment in
                let presentation = presentations[segment.id] ?? .init(identity: "unknown", label: .unknown)
                return .init(id: segment.id, seconds: segment.start.seconds,
                             speaker: MeetingTranscriptExporter.speakerLabel(for: presentation), text: segment.text)
            }
    }

    /// An older passage may begin on a marker that now reads as an empty word. Keep the
    /// original source identity, speaker and time without inserting it into new summaries.
    static func citationSources(for session: MeetingSession) -> [PichiMeetingSummaryTurn] {
        let current = self.turns(for: session)
        guard session.transcriptSegments.contains(where: { $0.text.allSatisfy(\.isWhitespace) && $0.text != $0.$text.saved }) else { return current }
        let present = Set(current.map(\.id))
        return current + self.turns(for: session.asSaved).filter { !present.contains($0.id) }
    }

    /// What the model reads and cites. The recognizer saves one word per segment, and every source costs the
    /// request its number, time and speaker, so neighbouring words of one speaker travel as one excerpt.
    /// An excerpt has the identity and time of its first segment, and no source grows past one citation. A pause
    /// ends it, so a decision and its later change stay separate sources.
    static func passages(_ turns: [PichiMeetingSummaryTurn], maximumCharacters: Int = 400) -> [PichiMeetingSummaryTurn] {
        var passages: [PichiMeetingSummaryTurn] = []
        var previousSeconds = -TimeInterval.infinity
        for turn in turns {
            defer { previousSeconds = turn.seconds }
            let text = self.normalized(turn.text)
            guard let last = passages.last, last.speaker == turn.speaker, turn.seconds - previousSeconds <= 5,
                  last.text.count + 1 + text.count <= maximumCharacters,
                  // Past half of the room a finished sentence closes the excerpt, so quotes read as whole thoughts.
                  last.text.count < maximumCharacters / 2 || !(last.text.last.map { ".?!…".contains($0) } ?? false)
            else {
                passages.append(turn)
                continue
            }
            passages[passages.count - 1] = .init(id: last.id, seconds: last.seconds, speaker: last.speaker,
                                                 text: self.normalized(last.text) + " " + text)
        }
        return passages
    }

    static func fingerprint(_ session: MeetingSession) -> String {
        // Language, names, corrections, gaps and meeting times invalidate the artifact. The
        // title does not: the model reads it as a heading, but renaming changes none of the words.
        self.digest(session, title: nil)
    }

    /// The fingerprint in files written while it still included the title.
    static func titledFingerprint(_ session: MeetingSession) -> String {
        self.digest(session, title: session.title)
    }

    private static func digest(_ session: MeetingSession, title: String?) -> String {
        let session = session.asSaved
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        struct Snapshot: Encodable {
            let title: String?
            let language: String
            let startedAt: Date
            let endedAt: Date?
            let turns: [PichiMeetingSummaryTurn]
            let gaps: [MeetingTranscriptCoverageGap]?
            let attribution: [MeetingTranscriptSpeakerAttribution]?
        }
        let data = (try? encoder.encode(Snapshot(title: title, language: session.languageCode,
                                                startedAt: session.startedAt, endedAt: session.endedAt,
                                                turns: turns(for: session), gaps: session.transcriptCoverageGaps,
                                                attribution: session.transcriptSegments.contains { $0.speakerAttribution != nil }
                                                    ? session.transcriptSegments.compactMap(\.speakerAttribution) : nil))) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func chunks(_ turns: [PichiMeetingSummaryTurn], maximumCharacters: Int = 8000) -> [[PichiMeetingSummaryTurn]] {
        let limit = max(1000, maximumCharacters)
        var chunks: [[PichiMeetingSummaryTurn]] = []
        var current: [PichiMeetingSummaryTurn] = []
        var size = 0
        for turn in turns {
            // A single long edited turn must also fit. Keep the original ID for citations.
            var remaining = turn.text[...]
            while !remaining.isEmpty {
                let overhead = turn.speaker.count + 160
                let length = min(remaining.count, max(1, limit - overhead))
                let end = remaining.index(remaining.startIndex, offsetBy: length)
                let part = String(remaining[..<end])
                let cost = part.count + overhead
                if !current.isEmpty, size + cost > limit {
                    chunks.append(current)
                    current = []
                    size = 0
                }
                current.append(.init(id: turn.id, seconds: turn.seconds, speaker: turn.speaker, text: part))
                size += cost
                remaining = remaining[end...]
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// Recovery must not create new fragments with the same source identity/time.
    /// Ledger reconciliation accepts only strictly later sources, so tied-time and
    /// repeated-ID groups remain atomic. Choose the safe cut nearest half the cost.
    static func recoveryParts(_ turns: [PichiMeetingSummaryTurn]) -> [[PichiMeetingSummaryTurn]]? {
        guard turns.count > 1 else { return nil }
        let costs = turns.map { $0.text.count + $0.speaker.count + 160 }
        let size = costs.reduce(0, +)
        guard size > 1000 else { return nil }
        var prefixCost = 0
        var bestCut: Int?
        var bestDistance = Int.max
        for cut in 1..<turns.count {
            prefixCost += costs[cut - 1]
            guard turns[cut - 1].seconds < turns[cut].seconds,
                  Set(turns[..<cut].map(\.id)).isDisjoint(with: Set(turns[cut...].map(\.id)))
            else { continue }
            let distance = abs(size - 2 * prefixCost)
            if distance < bestDistance { bestCut = cut; bestDistance = distance }
        }
        guard let cut = bestCut else { return nil }
        return [Array(turns[..<cut]), Array(turns[cut...])]
    }

    /// Bound structured citation choices to short, literal excerpts. Splitting at
    /// word boundaries preserves every source character without rewriting speech.
    static func evidenceChoices(_ turns: [PichiMeetingSummaryTurn], maximumCharacters: Int = 400) -> [PichiMeetingSummaryEvidence] {
        let limit = max(1, min(500, maximumCharacters))
        var choices: [PichiMeetingSummaryEvidence] = []
        for turn in turns {
            var remaining = turn.text[...]
            while !remaining.isEmpty {
                var end = remaining.index(remaining.startIndex, offsetBy: min(limit, remaining.count))
                if end != remaining.endIndex,
                   let boundary = remaining[..<end].lastIndex(where: \.isWhitespace), boundary != remaining.startIndex {
                    end = remaining.index(after: boundary)
                }
                let quote = String(remaining[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !quote.isEmpty { choices.append(.init(segmentID: turn.id, quote: quote)) }
                remaining = remaining[end...]
            }
        }
        // Repeated passages remain separate chronological occurrences in the
        // request. Dropping a repeated agreement could erase reinstatement.
        return choices
    }
}

/// Per-attempt resource limits and protocol settings. Longer work remains sequential;
/// opting in does not enable reasoning on a model that has no configured support.
nonisolated struct PichiMeetingSummaryExecution: Sendable, Equatable {
    let contextTokens: Int
    let outputTokens: Int
    let requestSeconds: TimeInterval
    let attemptSeconds: TimeInterval
    var reasoningParameter: String? = nil
    var reasoningValue: String? = nil

    static let standard = Self(contextTokens: 8192, outputTokens: 3000, requestSeconds: 180, attemptSeconds: 600)
    static let extended = Self(contextTokens: 16384, outputTokens: 8192, requestSeconds: 900, attemptSeconds: 3600)

    var identity: String {
        "\(self.contextTokens)|\(self.outputTokens)|\(self.requestSeconds)|\(self.attemptSeconds)|\(self.reasoningParameter ?? "")|\(self.reasoningValue ?? "")"
    }

    func validate() throws {
        guard (8192...16384).contains(self.contextTokens), (1...8192).contains(self.outputTokens),
              self.outputTokens < self.contextTokens,
              self.requestSeconds.isFinite, self.attemptSeconds.isFinite,
              self.requestSeconds > 0, self.requestSeconds <= self.attemptSeconds,
              self.attemptSeconds <= 3600,
              (self.reasoningParameter == nil) == (self.reasoningValue == nil)
        else { throw PichiMeetingSummaryError.notConfigured }
        if let parameter = self.reasoningParameter, let value = self.reasoningValue {
            guard ["think", "thinking", "enable_thinking", "reasoning_effort"].contains(parameter),
                  !value.isEmpty, value.count <= 32
            else { throw PichiMeetingSummaryError.notConfigured }
        }
    }
}

nonisolated enum PichiMeetingSummaryError: LocalizedError {
    case notConfigured, localEndpointRequired, insecureEndpoint, unsupportedProvider, emptyTranscript, invalidOutput, invalidEvidence, tooManyChunks, outputLimit, timeLimit
    var errorDescription: String? {
        switch self {
        case .notConfigured: AppLocalization.text("Choose an installed model and configure its API endpoint before generating a summary.")
        case .localEndpointRequired: AppLocalization.text("Local mode requires a localhost endpoint. To use a server, select the configured AI provider.")
        case .insecureEndpoint: AppLocalization.text("Remote summaries require an HTTPS endpoint.")
        case .unsupportedProvider: AppLocalization.text("Choose an OpenAI-compatible provider in AI Enhancement settings, such as Ollama, LM Studio or OpenRouter.")
        case .emptyTranscript: AppLocalization.text("This meeting has no completed transcript to summarize.")
        case .invalidOutput: AppLocalization.text("The model did not return a valid structured summary. Try a different model. The transcript is safe.")
        case .outputLimit: AppLocalization.text("The model reached the output limit before completing the structured summary. Try turning off thinking or choosing the extended processing budget. The transcript and previous summary are safe.")
        case .invalidEvidence: AppLocalization.text("The model returned an unsupported source, owner or date. The result was rejected. The transcript is safe.")
        case .timeLimit: AppLocalization.text("The summary time limit was reached. The transcript and previous summary are safe.")
        case .tooManyChunks: AppLocalization.text("This transcript is too large to summarize in one operation.")
        }
    }
}


nonisolated struct PichiMeetingSummaryArtifact: Codable, Sendable {
    let version: Int
    var transcriptHash: String
    let configurationIdentity: String
    let generatedAt: Date
    let document: PichiMeetingSummaryDocument
    var baseConfigurationIdentity: String? = nil
    var modelArtifactID: String? = nil

    /// Shared read boundary for the UI and read-only helper. Credentials and
    /// live model discovery are not needed to check source/currentness validity.
    func validated(for session: MeetingSession) throws -> Self {
        try session.validateTranscriptStructure()
        guard self.version == 6,
              self.transcriptHash == PichiMeetingSummaryInput.fingerprint(session)
              || self.transcriptHash == PichiMeetingSummaryInput.titledFingerprint(session)
        else {
            throw PichiMeetingSummaryError.invalidOutput
        }
        // A quotation can be older than the reading of a sign the model could not write.
        let turns = PichiMeetingSummaryInput.turns(for: session), saved = PichiMeetingSummaryInput.turns(for: session.asSaved)
        let sources = turns + PichiMeetingSummaryInput.passages(turns)
        // The decoded quote alone cannot tell an old recognizer marker from a literal typed by a person.
        // Only restore a literal that actually occurs in the readable source with that identity.
        let document = self.document.restoringLiteralQuotes(in: sources)
        return Self(version: self.version, transcriptHash: self.transcriptHash,
                    configurationIdentity: self.configurationIdentity, generatedAt: self.generatedAt,
                    // Older files cite single segments, newer ones cite the excerpts joined from them.
                    document: try document.validated(against: saved == turns ? sources : sources + saved + PichiMeetingSummaryInput.passages(saved)).readable,
                    baseConfigurationIdentity: self.baseConfigurationIdentity, modelArtifactID: self.modelArtifactID)
    }

    /// Restamp an older file before a rename, while the old title can still verify it.
    /// A file that no longer matches the meeting is left as it is.
    static func migrateTitledFingerprint(in directory: URL, for session: MeetingSession) throws {
        let url = directory.appendingPathComponent("pichi-meeting-summary.json")
        guard var artifact = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: url)),
              artifact.version == 6,
              artifact.transcriptHash == PichiMeetingSummaryInput.titledFingerprint(session)
        else { return }
        artifact.transcriptHash = PichiMeetingSummaryInput.fingerprint(session)
        try JSONEncoder().encode(artifact).write(to: url, options: .atomic)
    }
}

extension PichiMeetingSummaryDocument {
    /// Summary data keeps the English owner marker for the model and saved files.
    /// People read it in their own language.
    nonisolated static func readableName(_ name: String, language: PichiInterfaceLanguage, bundle: Bundle = .main) -> String {
        name == AppLocalization.text("You", language: .english, bundle: bundle)
            ? AppLocalization.text("You", language: language, bundle: bundle) : name
    }

    /// Assemble readable Markdown from canonical structured fields. Source text
    /// remains literal when rendered; escaped punctuation cannot create links/HTML.
    nonisolated func copyMarkdown(language: PichiInterfaceLanguage, bundle: Bundle = .main, sources: [PichiMeetingSummaryTurn] = []) -> String {
        func literal(_ value: String) -> String {
            value.reduce(into: "") { result, character in
                // Escaping ':' also prevents Foundation's URL scanner from
                // swallowing subsequent literal escapes in a URL or HTML tag.
                if "\\`*_{}[]()#+-.!|><&:".contains(character) { result.append("\\") }
                result.append(character)
            }
        }
        var sections: [(String, [PichiMeetingSummaryItem], Bool)] = [
            ("Recap", self.summary, false), ("Decisions", self.decisions, false),
            ("Action items", self.actions, true), ("Questions and answers", self.openQuestions, false),
        ]
        if let changes = self.changes, !changes.isEmpty { sections.append(("Corrections", changes, false)) }
        if let answers = self.answers, !answers.isEmpty { sections.append(("Answers", answers, false)) }
        return sections.map { key, items, actions in
            "## " + literal(AppLocalization.text(key, language: language, bundle: bundle)) + "\n\n" + items.map { item in
                var lines: [String] = []
                if actions, let title = item.title { lines.append("### " + literal(title)) }
                let marker = (item.superseded == true ? AppLocalization.text(item.status == .completed ? "[Completed later] " : "[Superseded] ", language: language, bundle: bundle) : "")
                    + (item.resolved == true ? AppLocalization.text("[Answered] ", language: language, bundle: bundle) : "")
                lines.append(literal(marker + item.text))
                if actions {
                    if item.superseded != true, let status = item.status?.text(language: language, bundle: bundle) {
                        lines.append("- " + literal(AppLocalization.format("Status: %@", language: language, bundle: bundle, arguments: [status])))
                    }
                    if let urgency = item.urgency?.text(language: language, bundle: bundle) {
                        lines.append("- " + literal(AppLocalization.format("Urgency: %@", language: language, bundle: bundle, arguments: [urgency])))
                    }
                }
                if let owner = item.owner {
                    lines.append("- " + literal(AppLocalization.text("Owner: ", language: language, bundle: bundle)
                        + Self.readableName(owner, language: language, bundle: bundle)))
                }
                if let deadline = item.deadline { lines.append("- " + literal(AppLocalization.text("Due: ", language: language, bundle: bundle) + deadline)) }
                for evidence in item.evidence {
                    if let turn = sources.first(where: { $0.id == evidence.segmentID }), turn.seconds.isFinite, turn.seconds < Double(Int.max) {
                        let seconds = Int(max(0, turn.seconds))
                        lines.append("> " + literal("\(seconds / 60):\(String(format: "%02d", seconds % 60)) · \(Self.readableName(turn.speaker, language: language, bundle: bundle))"))
                    }
                    lines.append(evidence.quote.components(separatedBy: .newlines).map { "> " + literal($0) }.joined(separator: "\n"))
                }
                return lines.joined(separator: "\n\n")
            }.joined(separator: "\n\n")
        }.joined(separator: "\n\n")
    }
}
