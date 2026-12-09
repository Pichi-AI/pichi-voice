import AppKit
import SwiftUI

/// A cached reading projection keeps the original correction/playback members while the
/// desktop renders one row per readable turn. Its source stamp rejects a retired session/edit.
nonisolated struct MeetingResultTranscriptProjection: Equatable, Sendable {
    struct Row: Identifiable, Equatable, Sendable {
        let paragraph: MeetingTranscriptExporter.DisplayParagraph
        let presentation: MeetingSpeakerPresentation
        var id: MeetingTranscriptSegmentID { self.paragraph.id }
        var memberIDs: [MeetingTranscriptSegmentID] { self.paragraph.segments.map(\.id) }
    }

    let source: MeetingTranscriptExporter.ReadingInput
    private let readingRows: [Row]
    private let rowsIncludingEchoes: [Row]

    /// Row construction also walks the complete source. Keep it off the UI actor
    /// with contextual grouping, and join cancellation before returning.
    static func make(for session: MeetingSession) async throws -> Self {
        try Task.checkCancellation()
        let work = Task.detached(priority: .userInitiated) {
            let paragraphs = try await MeetingTranscriptExporter.readingParagraphs(for: session)
            try Task.checkCancellation()
            let value = Self(session: session, paragraphs: paragraphs)
            try Task.checkCancellation()
            return value
        }
        return try await withTaskCancellationHandler {
            let value = try await work.value
            try Task.checkCancellation()
            return value
        } onCancel: { work.cancel() }
    }

    init(session: MeetingSession, paragraphs: [MeetingTranscriptExporter.DisplayParagraph]) {
        self.source = MeetingTranscriptExporter.ReadingInput(session)
        let names = Dictionary(uniqueKeysWithValues: session.activeSpeakers.map { ($0.id, $0.displayName) })
        func row(_ paragraph: MeetingTranscriptExporter.DisplayParagraph) -> Row {
            Row(paragraph: paragraph, presentation: MeetingTranscriptExporter.speakerPresentation(
                for: paragraph, in: session, speakerNames: names))
        }
        self.readingRows = paragraphs.map(row)
        // Revealing probable echoes is an evidence view: individual original members keep
        // chronology even when an echo fell inside a normal reading turn. Single-member
        // playback stays valid without inventing grouped intervals around excluded echoes.
        let owners = Dictionary(self.readingRows.flatMap { value in
            value.memberIDs.map { ($0, value.presentation) }
        }, uniquingKeysWith: { first, _ in first })
        self.rowsIncludingEchoes = session.transcriptSegments.enumerated().sorted {
            ($0.element.start, $0.element.end, $0.offset) < ($1.element.start, $1.element.end, $1.offset)
        }.compactMap { _, member in
            let paragraph = MeetingTranscriptExporter.DisplayParagraph(segments: [member])
            if member.isEcho { return row(paragraph) }
            guard let owner = owners[member.id] else { return nil }
            return Row(paragraph: paragraph, presentation: owner)
        }
    }

    func rows(matching source: MeetingTranscriptExporter.ReadingInput, includeEchoes: Bool) -> [Row] {
        guard self.source == source else { return [] }
        return includeEchoes ? self.rowsIncludingEchoes : self.readingRows
    }
}

/// Multi-member reading rows still edit/name one original, revision-checked source member.
/// This draft owns no mutation and can be dismissed without changing transcript evidence.
nonisolated struct MeetingTranscriptMemberSelection: Identifiable {
    enum Purpose { case editText, nameSpeaker }
    let paragraph: MeetingTranscriptExporter.DisplayParagraph
    let purpose: Purpose
    var id: MeetingTranscriptSegmentID { self.paragraph.id }

    func members(matching query: String) -> [MeetingTranscriptSegment] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? self.paragraph.segments : self.paragraph.segments.filter {
            $0.text.localizedCaseInsensitiveContains(query)
        }
    }

    func member(id: MeetingTranscriptSegmentID) -> MeetingTranscriptSegment? {
        self.paragraph.segments.first { $0.id == id }
    }
}

extension MeetingTrackHealth {
    /// Fixed capture warnings are UI resources. Unstructured writer errors remain diagnostics.
    /// Rendering never rewrites the English detail retained in the session manifest.
    func localizedStatusText(language: PichiInterfaceLanguage, bundle: Bundle = .main) -> String {
        switch self.status {
        case .waiting: return AppLocalization.text("Waiting for audio", language: language, bundle: bundle)
        case .healthy: return AppLocalization.text("Receiving audio", language: language, bundle: bundle)
        case .stopped: return AppLocalization.text("Stopped", language: language, bundle: bundle)
        case .degraded, .unavailable:
            guard let detail = self.detail else {
                return self.status == .degraded
                    ? AppLocalization.text("Audio source degraded", language: language, bundle: bundle)
                    : AppLocalization.text("Audio source unavailable", language: language, bundle: bundle)
            }
            switch detail {
            case "No meeting audio is being captured while your microphone is active.":
                return AppLocalization.text("No meeting audio is being captured while your microphone is active.", language: language, bundle: bundle)
            case "Capture delivered an invalid audio sample.":
                return AppLocalization.text("Capture delivered an invalid audio sample.", language: language, bundle: bundle)
            case "Capture delivered audio without a valid presentation timestamp.":
                return AppLocalization.text("Capture delivered audio without a valid presentation timestamp.", language: language, bundle: bundle)
            case "Capture delivered audio from a retired producer epoch.":
                return AppLocalization.text("Capture delivered audio from a retired producer epoch.", language: language, bundle: bundle)
            case "Capture audio could not be normalized onto the meeting timeline.":
                return AppLocalization.text("Capture audio could not be normalized onto the meeting timeline.", language: language, bundle: bundle)
            case "Audio chunk timing was not monotonic.":
                return AppLocalization.text("Audio chunk timing was not monotonic.", language: language, bundle: bundle)
            default:
                return detail
            }
        }
    }
}
