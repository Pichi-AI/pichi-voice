import AppKit
import SwiftUI

extension MeetingSession {
    /// Names this meeting's title field on every page and in the list. Scoped to the owning profile, so a profile
    /// switch ends an inline rename even for the same meeting id.
    var editableTitleID: String {
        "\(self.profileOwnership?.profileID ?? MeetingProfileOwnership.guest.profileID):\(self.id)"
    }
}

/// A cached reading projection keeps the original correction/playback members while the
/// desktop renders one row per readable turn. Its source stamp rejects a retired session/edit.
nonisolated struct MeetingResultTranscriptProjection: Equatable, Sendable {
    struct Row: Identifiable, Equatable, Sendable {
        let paragraph: MeetingTranscriptExporter.DisplayParagraph
        let presentation: MeetingSpeakerPresentation
        var id: MeetingTranscriptSegmentID { self.paragraph.id }
        var memberIDs: [MeetingTranscriptSegmentID] { self.paragraph.segments.map(\.id) }
    }

    struct Document: Equatable, Sendable {
        struct Navigation {
            let index: Int
            let previous: Int?
            let next: Int?
            let isEditing: Bool

            init(requested: Int, pageCount: Int, isEditing: Bool) {
                self.index = max(0, min(requested, pageCount - 1))
                self.isEditing = isEditing
                // Replacing the page destroys its editor. Keep the draft mounted until Save or Cancel.
                self.previous = !isEditing && self.index > 0 ? self.index - 1 : nil
                self.next = !isEditing && self.index + 1 < pageCount ? self.index + 1 : nil
            }

            /// A draft is mounted only on the page that renders its turn. A refresh can move the
            /// turn to another page or remove it; the pager must not stay locked for a hidden draft.
            init(requested: Int, document: Document, editing segmentID: MeetingTranscriptSegmentID?) {
                let index = max(0, min(requested, document.pages.count - 1))
                let isEditing = segmentID.map { document.page(index, renders: $0) } ?? false
                self.init(requested: requested, pageCount: document.pages.count, isEditing: isEditing)
            }
        }

        struct Entry: Identifiable, Equatable, Sendable {
            let rowIndex: Int
            let id: MeetingTranscriptSegmentID
            let text: String
        }

        // Bound both the number of controls installed in the native hierarchy and the
        // text SwiftUI must lay out at once. One speaker can talk for an entire meeting.
        static let maximumRowsPerPage = 24
        static let maximumCharactersPerPage = 4096
        let rows: [Row]
        let pages: [[Entry]]
        let participantIDs: Set<SessionSpeakerID>

        init(_ rows: [Row]) {
            self.rows = rows
            self.participantIDs = Set(rows.compactMap { $0.presentation.participantID })
            var pages: [[Entry]] = []
            var page: [Entry] = []
            var characterCount = 0
            func finishPage() {
                if !page.isEmpty { pages.append(page) }
                page = []
                characterCount = 0
            }

            for (index, row) in rows.enumerated() {
                var remaining = row.paragraph.text[...]
                // A continuation keeps the original turn for editing, speaker assignment
                // and playback. Only its displayed text is sliced, on a Character boundary.
                while let limit = remaining.index(remaining.startIndex, offsetBy: Self.maximumCharactersPerPage,
                                                   limitedBy: remaining.endIndex), limit < remaining.endIndex {
                    finishPage()
                    let space = remaining[..<limit].lastIndex(where: \.isWhitespace)
                    let end = space.map { remaining.index(after: $0) } ?? limit
                    pages.append([Entry(rowIndex: index, id: row.id, text: String(remaining[..<end]))])
                    remaining = remaining[end...]
                }
                let length = remaining.count
                if page.count == Self.maximumRowsPerPage || characterCount + length > Self.maximumCharactersPerPage {
                    finishPage()
                }
                page.append(Entry(rowIndex: index, id: row.id, text: String(remaining)))
                characterCount += length
            }
            finishPage()
            self.pages = pages
        }

        /// Whether the page at `index` shows a turn that contains `segmentID`.
        func page(_ index: Int, renders segmentID: MeetingTranscriptSegmentID) -> Bool {
            guard self.pages.indices.contains(index) else { return false }
            return self.pages[index].contains { entry in
                self.rows[entry.rowIndex].paragraph.segments.contains { $0.id == segmentID }
            }
        }
    }

    let source: MeetingTranscriptExporter.ReadingInput
    let readableSpeakers: [MeetingSessionSpeaker]
    private let readingDocument: Document
    private let documentIncludingEchoes: Document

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
        self.readableSpeakers = session.readableSpeakers
        let names = Dictionary(uniqueKeysWithValues: session.activeSpeakers.map { ($0.id, $0.displayName) })
        func row(_ paragraph: MeetingTranscriptExporter.DisplayParagraph) -> Row {
            Row(paragraph: paragraph, presentation: MeetingTranscriptExporter.speakerPresentation(
                for: paragraph, in: session, speakerNames: names))
        }
        let readingRows = paragraphs.map(row)
        self.readingDocument = Document(readingRows)
        // Revealing probable echoes is an evidence view: individual original members keep
        // chronology even when an echo fell inside a normal reading turn. Single-member
        // playback stays valid without inventing grouped intervals around excluded echoes.
        let owners = Dictionary(readingRows.flatMap { value in
            value.memberIDs.map { ($0, value.presentation) }
        }, uniquingKeysWith: { first, _ in first })
        self.documentIncludingEchoes = Document(session.transcriptSegments.enumerated().sorted {
            ($0.element.start, $0.element.end, $0.offset) < ($1.element.start, $1.element.end, $1.offset)
        }.compactMap { _, member in
            let paragraph = MeetingTranscriptExporter.DisplayParagraph(segments: [member])
            if member.isEcho { return row(paragraph) }
            guard let owner = owners[member.id] else { return nil }
            return Row(paragraph: paragraph, presentation: owner)
        })
    }

    func rows(matching source: MeetingTranscriptExporter.ReadingInput, includeEchoes: Bool) -> [Row] {
        self.document(matching: source, includeEchoes: includeEchoes)?.rows ?? []
    }

    func document(matching source: MeetingTranscriptExporter.ReadingInput, includeEchoes: Bool) -> Document? {
        guard self.source == source else { return nil }
        return includeEchoes ? self.documentIncludingEchoes : self.readingDocument
    }

    /// Whether this is the transcript of `source`, perhaps from before a correction. A correction keeps every
    /// stored word, so the open page stays where it is until the corrected text is regrouped. Another meeting,
    /// another profile, a hidden or a new transcript is never shown from here.
    func isVersion(of source: MeetingTranscriptExporter.ReadingInput) -> Bool {
        self.source == source || (self.source.sessionID == source.sessionID && self.source.ownership == source.ownership
            && self.source.state == source.state
            && self.source.segments.elementsEqual(source.segments) { $0.id == $1.id })
    }

    func document(latestFor source: MeetingTranscriptExporter.ReadingInput, includeEchoes: Bool) -> Document? {
        guard self.isVersion(of: source) else { return nil }
        return includeEchoes ? self.documentIncludingEchoes : self.readingDocument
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

private struct MeetingTrackLevelsKey: EnvironmentKey {
    static let defaultValue: MeetingTrackLevels? = nil
}

extension EnvironmentValues {
    /// The levels of the running recording, set by the meeting page and the recording pill.
    var meetingTrackLevels: MeetingTrackLevels? {
        get { self[MeetingTrackLevelsKey.self] }
        set { self[MeetingTrackLevelsKey.self] = newValue }
    }
}

/// Draws one level. Only this view changes with it: levels move several times a second for a whole meeting,
/// and recomputing the window that often kept a processor core busy.
struct MeetingTrackLevel<Meter: View>: View {
    let kind: MeetingAudioTrackKind
    var shownWithoutRecording: Float = 0
    @ViewBuilder let meter: (Float) -> Meter

    @Environment(\.meetingTrackLevels) private var levels

    var body: some View {
        if let levels {
            Live(levels: levels, kind: self.kind, meter: self.meter)
        } else {
            self.meter(self.shownWithoutRecording)
        }
    }

    private struct Live: View {
        @ObservedObject var levels: MeetingTrackLevels
        let kind: MeetingAudioTrackKind
        let meter: (Float) -> Meter

        var body: some View { self.meter(self.levels.values[self.kind] ?? 0) }
    }
}

extension View {
    /// Reports the pointer over a transcript paragraph and over the gap above it, so the pointer
    /// reaches buttons drawn in that gap without leaving the paragraph.
    func pichiPointedParagraph(_ isPointed: Binding<Bool>, gap: CGFloat) -> some View {
        self.padding(.top, gap)
            .contentShape(Rectangle())
            .onHover { isPointed.wrappedValue = $0 }
            .onDisappear { isPointed.wrappedValue = false }
            .padding(.top, -gap)
    }
}
