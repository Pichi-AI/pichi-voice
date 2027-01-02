import AppKit
import SwiftUI

extension MeetingSession {
    /// Names this meeting's title field on every page and in the list. Scoped to the owning profile, so a profile
    /// switch ends an inline rename even for the same meeting id.
    var editableTitleID: String {
        "\(self.profileOwnership?.profileID ?? MeetingProfileOwnership.guest.profileID):\(self.id)"
    }
}

private struct ReadTranscriptAgainKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    /// Present only when the transcript of the open meeting could not be read.
    var readTranscriptAgain: (() -> Void)? {
        get { self[ReadTranscriptAgainKey.self] }
        set { self[ReadTranscriptAgainKey.self] = newValue }
    }
}

/// Stands where the transcript of a meeting will be while it is read from the disk.
struct MeetingTranscriptReadingNotice: View {
    @Environment(\.readTranscriptAgain) private var readAgain
    @Environment(\.theme) private var theme

    var body: some View {
        if let readAgain {
            HStack(spacing: self.theme.metrics.spacing.md) {
                FluidWarningLabel(AppLocalization.text("The completed transcript could not be loaded."))
                Button(AppLocalization.text("Try again"), action: readAgain)
                    .fluidAction()
                    .accessibilityIdentifier("meeting-transcript-read-again")
            }
        } else {
            ProgressView(AppLocalization.text("Preparing your transcript"))
                .accessibilityIdentifier("meeting-transcript-reading")
        }
    }
}

/// Says that a finished recording has no speakers and offers to find them in its saved audio. The redo sheet it opens
/// names what a new transcript replaces.
struct MeetingMissingSpeakersNotice: View {
    /// Nil while the saved audio cannot be processed, for example during another recording.
    let identify: (() -> Void)?
    @Environment(\.theme) private var theme

    static func applies(to session: MeetingSession) -> Bool {
        // A redo that failed or was cancelled leaves an attempt of its own, but the text shown is the last finished one's.
        let shown = session.processingAttempts.last { $0.stage == .completed && $0.completedAt != nil && $0.errorCode == nil }
        return CPUArchitecture.isAppleSilicon && session.state == .completed && session.hasRetryableAudio
            && PichiMeetingProviderFactory.isTranscriptOnlyDiarizationFingerprint(shown?.diarizationModel)
    }

    var body: some View {
        HStack(spacing: self.theme.metrics.spacing.md) {
            Label("Speakers are not identified in this recording.", systemImage: "person.2.slash")
                .foregroundStyle(self.theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            Button("Identify speakers") { self.identify?() }
                .fluidAction()
                .disabled(self.identify == nil)
                .accessibilityIdentifier("meeting-identify-speakers")
        }
        .font(self.theme.typography.bodySmall)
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

            @MainActor
            func textIdentity(in session: MeetingSession, page: Int) -> String {
                "\(session.editableTitleID):\(self.id):\(page)"
            }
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

        /// The same paragraphs with the words `segments` have now. A turn that fills several pages keeps its page breaks.
        fileprivate func corrected(by segments: [MeetingTranscriptSegmentID: MeetingTranscriptSegment]) -> Self {
            guard !segments.isEmpty else { return self }
            var pages = self.pages
            let rows = self.rows.enumerated().map { index, row in
                let old = row.paragraph
                guard old.segments.contains(where: { segments[$0.id] != nil }) else { return row }
                var paragraph = MeetingTranscriptExporter.DisplayParagraph(
                    segments: old.segments.map { segments[$0.id] ?? $0 },
                    containsLegacySpeakerBridge: old.containsLegacySpeakerBridge, projectedSpeakerID: old.projectedSpeakerID)
                paragraph.projectedSpeakerRecord = old.projectedSpeakerRecord
                paragraph.projectedSpeakerIndex = old.projectedSpeakerIndex
                paragraph.showsSpeakerLabel = old.showsSpeakerLabel
                if paragraph.text != old.text {
                    let parts = pages.indices.flatMap { page in
                        pages[page].indices.filter { pages[page][$0].rowIndex == index }.map { (page: page, entry: $0) }
                    }
                    var end = 0, start = 0
                    let ends = parts.map { part in
                        end += pages[part.page][part.entry].text.utf16.count
                        return end
                    }
                    let text = paragraph.text as NSString
                    for (part, end) in zip(parts, MeetingTranscriptTextCorrection.places(ends, of: old, in: paragraph)) {
                        let shown = text.substring(with: NSRange(location: start, length: end - start))
                        pages[part.page][part.entry] = Entry(rowIndex: index, id: row.id, text: shown)
                        start = end
                    }
                }
                return Row(paragraph: paragraph, presentation: row.presentation)
            }
            return Self(rows: rows, pages: pages)
        }

        /// The same pages with the participants `session` has now. `moved` tells whom words were given to since.
        fileprivate func named(as session: MeetingSession, moved: [MeetingTranscriptSegmentID: SessionSpeakerID]) -> Self {
            let names = Dictionary(session.activeSpeakers.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
            let known = Set(session.speakers.map(\.id))
            var presentations: [SessionSpeakerID: MeetingSpeakerPresentation] = [:]
            let rows = self.rows.map { row in
                guard let speakerID = moved[row.paragraph.captionSegment.id] ?? row.presentation.participantID,
                      known.contains(speakerID) else { return row }
                var paragraph = row.paragraph
                paragraph.projectedSpeakerID = speakerID
                paragraph.projectedSpeakerRecord = nil
                paragraph.showsSpeakerLabel = true
                let presentation = presentations[speakerID]
                    ?? MeetingTranscriptExporter.speakerPresentation(for: paragraph, in: session, speakerNames: names)
                presentations[speakerID] = presentation
                return Row(paragraph: paragraph, presentation: presentation)
            }
            return Self(rows: rows, pages: self.pages)
        }

        private init(rows: [Row], pages: [[Entry]]) {
            self.rows = rows
            self.pages = pages
            self.participantIDs = Set(rows.compactMap { $0.presentation.participantID })
        }

        /// Where an entry of the page at `index` begins in its turn, in UTF-16 units. A long turn fills several pages.
        func start(of entry: Entry, onPage index: Int) -> Int {
            self.pages.prefix(index).joined().reduce(0) { $1.rowIndex == entry.rowIndex ? $0 + $1.text.utf16.count : $0 }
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

    /// What each page of the transcript says.
    var pageTexts: [String] { self.readingDocument.pages.map { $0.map(\.text).joined(separator: "\n") } }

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

    /// What a page shows of `session`, whose `source` may have been corrected since this was made: the words and names
    /// the meeting has now, in the paragraphs of then until they are grouped again.
    func latest(for session: MeetingSession, _ source: MeetingTranscriptExporter.ReadingInput, includeEchoes: Bool)
        -> (document: Document, speakers: [MeetingSessionSpeaker])? {
        guard self.isVersion(of: source) else { return nil }
        let document = includeEchoes ? self.documentIncludingEchoes : self.readingDocument
        guard self.source != source else { return (document, self.readableSpeakers) }
        var corrected: [MeetingTranscriptSegmentID: MeetingTranscriptSegment] = [:]
        var moved: [MeetingTranscriptSegmentID: SessionSpeakerID] = [:]
        for (old, new) in zip(self.source.segments, source.segments) where old != new {
            corrected[new.id] = new
            guard new.isUserSpeakerAssigned == true, let speakerID = new.speakerID,
                  old.isUserSpeakerAssigned != true || old.speakerID != speakerID else { continue }
            moved[new.id] = speakerID
        }
        return (document.corrected(by: corrected).named(as: session, moved: moved), session.readableSpeakers)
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

/// Append the rest of the same bounded page after its opening lines draw. The
/// first editors keep their slots, selection and position. A page turn can reuse
/// all the mounted editors, and search and playback can address every line.
struct MeetingTranscriptPageRows<Row: View>: View {
    typealias Entry = MeetingResultTranscriptProjection.Document.Entry
    let entries: [Entry]
    let spacing: CGFloat
    let needsWholePage: Bool
    let row: (Entry) -> Row
    @Environment(\.transcriptEndRequested) private var endRequested
    @State private var hasDrawn = false

    var body: some View {
        let count = self.hasDrawn || self.needsWholePage || self.endRequested ? self.entries.count : 8
        VStack(alignment: .leading, spacing: self.spacing) {
            ForEach(Array(self.entries.prefix(count).enumerated()), id: \.offset) { _, entry in
                self.row(entry)
            }
        }
        .background {
            if !self.hasDrawn {
                FirstDrawObserver { self.hasDrawn = true }
            }
        }
    }
}
