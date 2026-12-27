import Foundation

nonisolated enum MeetingSummaryKind: String, CaseIterable, Identifiable, Codable {
    case executive, detailed, actions, decisions, participants, topics, custom
    var id: String {
        self.rawValue
    }

    var title: String {
        switch self {
        case .executive: "Executive summary"
        case .detailed: "Detailed summary"
        case .actions: "Action items"
        case .decisions: "Key decisions"
        case .participants: "Participants"
        case .topics: "Topics discussed"
        case .custom: "Custom prompt"
        }
    }
}

/// Persisted template summary data shared by the coordinator and platform UI.
/// Storage migration must not require the macOS model/UI controller on iOS.
nonisolated struct MeetingSavedSummary: Codable {
    static let currentTranscriptHashVersion = 2

    var transcriptHash: String
    let modelID: String
    let text: String
    var providerID: String?
    var providerName: String?
    var configurationHash: String?
    /// New summaries record the current prompt contract. A file written without one decodes as nil.
    var promptVersion: Int? = MeetingSummaryInput.currentPromptVersion
    var generatedAt: Date?
    /// The custom prompt a summary was written with, kept as a record.
    var promptHash: String?
    /// Display name of an on-device model, whose ID is not meant to be read.
    var modelName: String?
    /// Version 2 excludes the meeting title. A missing version uses the original full input.
    var transcriptHashVersion: Int?

    /// Summaries saved before providers were recorded came from the earlier on-device
    /// model, which was withdrawn for accuracy; they stay hidden. Older input/prompt
    /// contracts also require regeneration; their stored text is not deleted.
    var isShown: Bool {
        self.providerID != nil && self.promptVersion == MeetingSummaryInput.currentPromptVersion
    }

    /// The transcript or speaker names changed since this summary was written. It is still shown, with a warning.
    func isOutdated(for session: MeetingSession) -> Bool {
        let hash: String?
        switch self.transcriptHashVersion {
        case nil:
            hash = MeetingSummaryInput.fingerprint(MeetingSummaryInput.transcript(for: session.asSaved))
        case Self.currentTranscriptHashVersion:
            hash = MeetingSummaryInput.contentFingerprint(for: session)
        default:
            hash = nil
        }
        return hash != self.transcriptHash
    }

    /// Upgrade before saving a rename, while the original title can still verify old files.
    /// Each upgrade remains valid even if a later write (including the rename) fails.
    static func migrateLegacySummaries(in directory: URL, for session: MeetingSession) throws {
        // Most recordings have no legacy summary. Build large reading projections only
        // after finding a candidate, and at most once for all summary kinds.
        var legacyHash: String?
        var contentHash: String?
        for kind in MeetingSummaryKind.allCases {
            let url = directory.appendingPathComponent("manual-summary-\(kind.rawValue).json")
            guard var saved = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: url)),
                  saved.transcriptHashVersion == nil,
                  saved.providerID != nil,
                  saved.promptVersion == MeetingSummaryInput.currentPromptVersion
            else { continue }
            let originalHash = legacyHash ?? MeetingSummaryInput.fingerprint(MeetingSummaryInput.transcript(for: session.asSaved))
            legacyHash = originalHash
            guard saved.transcriptHash == originalHash else { continue }
            let migratedHash = contentHash ?? MeetingSummaryInput.contentFingerprint(for: session)
            contentHash = migratedHash
            saved.transcriptHash = migratedHash
            saved.transcriptHashVersion = Self.currentTranscriptHashVersion
            try JSONEncoder().encode(saved).write(to: url, options: .atomic)
        }
    }
}
