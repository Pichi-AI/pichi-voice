import Combine
import Foundation

/// Corrects words of one open recording. A correction shows at once, is saved behind it and teaches the
/// dictionary, and one undo takes all of that back.
@MainActor final class MobileTranscriptWords: ObservableObject {
    typealias Paragraph = MeetingTranscriptExporter.DisplayParagraph

    /// What a tap on a word offers. The place is wider than the word when recognition had split it.
    struct Offer: Equatable {
        let place: NSRange
        let words: [String]
        /// What recognition wrote, when the place was corrected.
        let heard: String?
    }

    /// The line under the text after a correction.
    struct Notice: Identifiable, Equatable {
        enum Kind: Equatable {
            /// Cleanup hides a private word even when a person writes it. `dictionary` is nil when the correction was not to teach
            /// anything.
            case corrected(places: Int, dictionary: MobileWordDictionary.Outcome?, isHidden: Bool)
            case turnedOn(MobileWordList, places: Int)
            case nothingToCorrect
            case failed(String)
        }

        let id = UUID()
        let kind: Kind
        /// Places that read the same and were left alone.
        fileprivate(set) var others: Others?
        /// A dictionary that is off and holds the word.
        fileprivate(set) var list: MobileWordList?
        fileprivate var step: Step?

        var canUndo: Bool { self.step != nil }
        /// The word can also be recognized by its sound from now on.
        var hasSound: Bool { self.step?.sample != nil }
    }

    struct Others: Equatable {
        let count: Int
        fileprivate let shown: String
        fileprivate let heard: String
        fileprivate let written: String
    }

    fileprivate typealias Step = MobileWordDictionary.Step

    /// The text as it reads now, with corrections that are still being saved.
    @Published private(set) var paragraphs: [Paragraph]
    @Published var notice: Notice?
    /// A word is being typed, so the next touch only ends that.
    var isEditing: Bool { self.endEditing != nil }
    /// Saves the word that is being typed. The text that holds it sets this for as long.
    var endEditing: (() -> Void)?

    private(set) var session: MeetingSession
    private var saved: [Paragraph]
    /// Corrections on their way to the disk. One that waits for its turn is found again in the text the earlier ones leave.
    private var unsaved: [(id: UUID, edits: ([Paragraph]) -> [MeetingTranscriptWordEdit])] = []
    private var queue: Task<Void, Never>?
    private let coordinator: MeetingSessionCoordinator
    private let dictionary: MobileWordDictionary
    /// Where the sound of a recording lies.
    private let directory: @Sendable (MeetingSessionID) async -> URL?
    private let accept: @MainActor (MeetingSession) -> Void

    /// `accept` receives the recording after every save.
    init(
        _ paragraphs: [Paragraph],
        of session: MeetingSession,
        coordinator: MeetingSessionCoordinator,
        dictionary: MobileWordDictionary,
        profiles: PrivateProfileService = .shared,
        directory: @escaping @Sendable (MeetingSessionID) async -> URL? = { id in
            try? await AppServices.shared.meetingStore.existingSessionDirectory(for: id)
        },
        accept: @escaping @MainActor (MeetingSession) -> Void
    ) {
        self.paragraphs = paragraphs
        self.saved = paragraphs
        self.session = session
        self.coordinator = coordinator
        self.dictionary = dictionary
        self.directory = directory
        self.accept = accept
        profiles.register(self)
    }

    // MARK: - The text

    /// Whether these paragraphs are the text of the recording, even if a newer reading is on its way. A new
    /// transcription or another owner is another text.
    func isText(of session: MeetingSession) -> Bool {
        session.id == self.session.id && session.profileOwnership == self.session.profileOwnership
            && session.processingAttempts.last?.id == self.session.processingAttempts.last?.id
    }

    func show(_ paragraphs: [Paragraph], of session: MeetingSession) {
        // A reading of the recording as it was before the latest correction comes too late.
        guard session.updatedAt >= self.session.updatedAt else { return }
        self.session = session
        self.saved = paragraphs
        self.refresh()
        // Another change of the recording came after the correction the line speaks of.
        if let correction = self.notice?.step?.correction, correction != self.coordinator.latestCorrectionID(sessionID: session.id) {
            self.notice = nil
        }
    }

    /// Reads the dictionaries before the first tap needs them.
    func prepare() async {
        _ = await self.dictionary.active.prepared()
        _ = await self.dictionary.everything.prepared()
    }

    private func refresh() {
        let paragraphs = self.unsaved.reduce(self.saved) { Self.applying($1.edits($0), to: $0) }
        if paragraphs != self.paragraphs { self.paragraphs = paragraphs }
    }

    private static func applying(_ edits: [MeetingTranscriptWordEdit], to paragraphs: [Paragraph]) -> [Paragraph] {
        let edits = Dictionary(uniqueKeysWithValues: edits.map { ($0.segmentID, $0) })
        return paragraphs.map { $0.changing { row in
            guard let edit = edits[row.id], edit.expectedText == row.text else { return false }
            row.correctWords(edit.text)
            return true
        } }
    }

    // MARK: - One word

    /// Whether the text is still being transcribed or waits for that. The final one will take its place.
    var isUnfinished: Bool {
        switch self.coordinator.state {
        case .stopping(self.session.id), .processing(self.session.id, _): return true
        default: break
        }
        return self.coordinator.waitingProcessing.contains(self.session.id)
    }

    /// Whether words can be corrected yet. When they cannot, the line says from when on.
    func isReady() -> Bool {
        // Cleanup of private words never runs beside a recording or a transcription.
        let isCleanupHeld = self.session.piiRedactionEnabled == true && (self.coordinator.isRecording || self.coordinator.isProcessing)
        guard self.isUnfinished || isCleanupHeld else { return true }
        self.notice = Notice(kind: .failed(Self.message(for: MeetingCoordinatorError.activityInProgress)))
        return false
    }

    func paragraph(_ id: Paragraph.ID) -> Paragraph? { self.paragraphs.first { $0.id == id } }

    func offer(at place: NSRange, in paragraph: Paragraph) async -> Offer? {
        let words = TranscriptWords(paragraph)
        guard let range = Range(place, in: words.text) else { return nil }
        // People in the recording are the likeliest to be spoken of.
        let names = self.session.speakers.filter { $0.usesCustomDisplayName == true }
            .flatMap { $0.displayName.split(separator: " ") }.map { WordDictionaryFile.Word(text: String($0)) }
        let active = self.dictionary.active, everything = self.dictionary.everything
        let paragraphs = self.paragraphs, languageCode = self.session.languageCode
        return await Task.detached(priority: .userInitiated) {
            let dictionary = WordDictionaryCorrector(words: names, before: await active.prepared())
            if let change = words.changes.first(where: { $0.range == range }) {
                let others = dictionary.suggestions(for: change.heard, count: 4).filter {
                    let correction = WordDictionaryCorrector.Correction(range: range, text: $0, in: words.text[...])
                    return WordDictionaryIndex.folded(correction.text) != WordDictionaryIndex.folded(words.text[correction.range])
                }
                return Offer(place: place, words: Array(others.prefix(3)), heard: change.heard)
            }
            let found = dictionary.suggestions(at: range, in: words.text, count: 3)
            if !found.words.isEmpty || everything === active {
                return Offer(place: NSRange(found.place, in: words.text), words: found.words, heard: nil)
            }
            // A dictionary that is off is worth a word only where it would write that word by itself.
            let isRussian = MobileWordDictionary.isRussian(paragraphs.map(\.text), languageCode: languageCode)
            let known = await everything.prepared().corrections(in: words.text, isRussian: isRussian).first { $0.range.overlaps(range) }
            return Offer(place: known.map { NSRange($0.range, in: words.text) } ?? place, words: known.map { [$0.text] } ?? [], heard: nil)
        }.value
    }

    /// Writes a word in place of the one shown. It changes at once here, then wherever the app would now
    /// write it by itself.
    func correct(_ shown: String, at place: NSRange, of id: Paragraph.ID, to text: String) {
        let written = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !written.isEmpty, written != shown else { return }
        func edits(in paragraphs: [Paragraph]) -> [MeetingTranscriptWordEdit]? {
            guard let words = paragraphs.first(where: { $0.id == id }).map(TranscriptWords.init),
                  let found = Self.locate(shown, near: place, of: id, in: [words]) else { return nil }
            return words.edits([.init(range: found.range, text: written, in: words.text[...])])
        }
        guard let changes = edits(in: self.paragraphs) else {
            self.notice = Notice(kind: .failed(Self.message(for: MeetingDomainError.staleTranscriptEdit)))
            return
        }
        // ".NET" typed for the "NET" of ".NET" changes nothing.
        guard !changes.isEmpty else { return }
        let job = UUID()
        self.unsaved.append((job, { edits(in: $0) ?? [] }))
        self.refresh()
        self.enqueue { try await self.save(job, to: written) { Self.locate(shown, near: place, of: id, in: $0) } }
    }

    /// The same correction in the places that were left alone.
    func correctOthers() {
        guard let others = self.notice?.others else { return }
        self.notice = nil
        self.enqueue {
            try await self.save(UUID(), to: others.written, everywhere: true) {
                TranscriptWords.place(like: others.shown, heard: others.heard, in: $0)
            }
        }
    }

    private func save(
        _ job: UUID, to written: String, everywhere: Bool = false,
        place: @escaping @Sendable ([TranscriptWords]) -> (paragraph: Int, range: Range<String.Index>)?
    ) async throws {
        defer { self.unsaved.removeAll { $0.id == job }; self.refresh() }
        let saved = self.saved, languageCode = self.session.languageCode, everything = self.dictionary.everything
        // Cleanup of private words forgets what recognition wrote.
        let isHeardForgotten = self.session.piiRedactionEnabled == true
        guard let target = await Task.detached(priority: .userInitiated, operation: { () async -> Target? in
            let paragraphs = saved.map(TranscriptWords.init), dictionary = await everything.prepared()
            return place(paragraphs).map { Target($0, in: paragraphs, written: written, by: dictionary, languageCode: languageCode) }
        }).value else { throw MeetingDomainError.staleTranscriptEdit }
        var step = Step()
        if !everywhere {
            step.lesson = await self.dictionary.learn(
                target.lesson,
                in: target.row.map { .init(recording: self.session.id, row: $0, offset: target.offset) },
                isHeardForgotten: isHeardForgotten,
                isOnlyOneInRow: target.isOnlyOneInRow,
                languageCode: languageCode,
                isRussian: target.isRussian
            )
        }
        do {
            let index = self.dictionary.active
            guard let fix = await Task.detached(priority: .userInitiated, operation: {
                await TranscriptWords.fix(
                    target.range,
                    of: target.paragraph,
                    to: written,
                    in: target.paragraphs,
                    by: index.prepared(),
                    isRussian: target.isRussian,
                    everywhere: everywhere
                )
            }).value else { throw MeetingDomainError.staleTranscriptEdit }
            self.unsaved = self.unsaved.map { $0.id == job ? (job, { _ in fix.edits }) : $0 }
            self.refresh()
            step.rows = Set(fix.edits.filter { $0.text != $0.expectedText }.map(\.segmentID))
            let session = try await self.commit(fix.edits, step: &step)
            if let lesson = step.lesson, lesson.outcome != nil {
                let rows = session.transcriptSegments.filter { target.spoken.contains($0.id) }
                if let sample = await self.dictionary.keepSound(lesson, of: rows, in: session, directory: self.directory(session.id)) {
                    step.sample = sample
                    self.dictionary.remember(sample, with: step.correction, of: session.id)
                }
            }
            let texts = Dictionary(uniqueKeysWithValues: fix.edits.map { ($0.segmentID, $0.text) })
            let isHidden = session.transcriptSegments.contains { row in texts[row.id].map { $0 != row.text } ?? false }
            // Without a lesson the dictionary could not be written.
            let outcome = everywhere ? nil : step.lesson.map(\.outcome) ?? .failed
            var notice = Notice(kind: .corrected(places: fix.places, dictionary: outcome, isHidden: isHidden), step: step)
            if !everywhere {
                if fix.others > 0, fix.sought.count > 2 {
                    notice.others = Others(count: fix.others, shown: fix.sought, heard: target.lesson.heard, written: target.lesson.written)
                } else {
                    notice.list = await self.dictionary.listToOffer(for: WordDictionaryLearning.said(written, as: target.lesson.heard))
                }
            }
            self.notice = notice
        } catch {
            if let lesson = step.lesson { self.dictionary.undo(lesson) }
            throw error
        }
    }

    /// The place a person pointed at. Earlier corrections may have moved it since.
    private nonisolated static func locate(
        _ shown: String, near place: NSRange, of id: Paragraph.ID, in paragraphs: [TranscriptWords]
    ) -> (paragraph: Int, range: Range<String.Index>)? {
        guard let paragraph = paragraphs.firstIndex(where: { $0.rows.first?.id == id }) else { return nil }
        let words = paragraphs[paragraph], text = words.text
        if let range = Range(place, in: text), text[range] == shown { return (paragraph, range) }
        func distance(_ range: Range<String.Index>) -> Int { abs(NSRange(range, in: text).location - place.location) }
        return text.ranges(of: shown).filter { words.words(in: $0) == $0 }.min { distance($0) < distance($1) }.map { (paragraph, $0) }
    }

    /// A place to correct and what the correction says about the word.
    private nonisolated struct Target: Sendable {
        let paragraphs: [TranscriptWords]
        let paragraph: Int
        let range: Range<String.Index>
        /// The row where the place begins.
        let row: MeetingTranscriptSegmentID?
        /// Measured in the original row so earlier corrections can change length.
        let offset: Int
        /// The rows that hold what was corrected and no other word, so their times are those of the word. Empty when a row holds more.
        let spoken: Set<MeetingTranscriptSegmentID>
        /// The row has no second word like this one.
        let isOnlyOneInRow: Bool
        let lesson: WordDictionaryLearning.Correction
        let isRussian: Bool

        init(
            _ place: (paragraph: Int, range: Range<String.Index>), in paragraphs: [TranscriptWords], written: String,
            by dictionary: WordDictionaryCorrector, languageCode: String
        ) {
            let words = paragraphs[place.paragraph]
            self.paragraphs = paragraphs
            self.paragraph = place.paragraph
            self.range = place.range
            let shown = words.text[place.range]
            let ranges = WordRowEdits.ranges(of: words.rows.map(\.text), in: words.text) ?? []
            let first = zip(words.rows, ranges).first { place.range.lowerBound < $0.1.upperBound }
            self.row = first?.0.id
            if let start = first?.1.lowerBound, start < place.range.lowerBound {
                self.offset = words.heard(at: start..<place.range.lowerBound).utf16.count
            } else {
                self.offset = 0
            }
            let touched = zip(words.rows, ranges).filter { $0.1.overlaps(place.range) }
            let isAlone = touched.allSatisfy { row in
                WordDictionaryCorrector.tokens(in: words.text).allSatisfy { !$0.overlaps(row.1) || place.range.contains($0.lowerBound) && $0.upperBound <= place.range.upperBound }
            }
            self.spoken = isAlone ? Set(touched.map(\.0.id)) : []
            self.isOnlyOneInRow = (first?.0.text.ranges(of: shown).count ?? 0) <= 1
            self.lesson = .init(
                heard: words.heard(at: place.range),
                shown: String(shown),
                written: TranscriptWords.spelling(written, at: place.range, of: place.paragraph, in: paragraphs, by: dictionary),
                startsSentence: words.startsSentence(at: place.range.lowerBound)
            )
            self.isRussian = MobileWordDictionary.isRussian(paragraphs.map(\.text), languageCode: languageCode)
        }
    }

    // MARK: - The whole dictionary

    /// Whether the open profile has a dictionary to correct by.
    var hasDictionary: Bool { self.dictionary.correction() != nil }

    /// Writes every dictionary word right, as a new recording would have it.
    func correctAll() { self.enqueue { try await self.correctAll(Step()) } }

    func turnOn(_ list: MobileWordList) {
        self.notice = nil
        self.enqueue {
            try self.dictionary.setEnabled(list, true)
            do { try await self.correctAll(Step(list: list)) } catch {
                // Without the correction there is no line to take this back from.
                try self.dictionary.setEnabled(list, false)
                throw error
            }
        }
    }

    private func correctAll(_ start: Step) async throws {
        var step = start
        let saved = self.saved, languageCode = self.session.languageCode, index = self.dictionary.active
        let found = await Task.detached(priority: .userInitiated) { () async -> (edits: [MeetingTranscriptWordEdit], places: Int)? in
            let paragraphs = saved.map(TranscriptWords.init), dictionary = await index.prepared()
            let isRussian = MobileWordDictionary.isRussian(paragraphs.map(\.text), languageCode: languageCode)
            var edits: [MeetingTranscriptWordEdit] = [], places = 0
            for words in paragraphs {
                let corrections = dictionary.corrections(in: words.text, isRussian: isRussian)
                guard !corrections.isEmpty else { continue }
                guard let changed = words.edits(corrections) else { return nil }
                edits += changed
                places += corrections.count
            }
            return (edits, places)
        }.value
        guard let found else { throw MeetingDomainError.staleTranscriptEdit }
        if !found.edits.isEmpty { try await self.commit(found.edits, step: &step) }
        if let list = start.list {
            self.notice = Notice(kind: .turnedOn(list, places: found.places), step: step)
        } else {
            self.notice = found.edits.isEmpty ? Notice(kind: .nothingToCorrect)
                : Notice(kind: .corrected(places: found.places, dictionary: nil, isHidden: false), step: step)
        }
    }

    // MARK: - Saving

    /// Corrections follow one another: each is made in the text the previous one left.
    private func enqueue(_ work: @escaping @MainActor () async throws -> Void) {
        let previous = self.queue
        self.queue = Task {
            await previous?.value
            do { try await work() } catch is CancellationError {} catch { self.notice = Notice(kind: .failed(Self.message(for: error))) }
        }
    }

    /// Closing the editor can enqueue one last correction.
    func finishEditing() async {
        self.endEditing?()
        await self.settle()
    }

    /// The recording once everything asked for so far is saved.
    @discardableResult
    func settle() async -> MeetingSession {
        await self.queue?.value
        return self.session
    }

    @discardableResult
    private func commit(_ edits: [MeetingTranscriptWordEdit], step: inout Step) async throws -> MeetingSession {
        let session = try await self.whenFree {
            try await self.coordinator.correctTranscriptWords(
                sessionID: self.session.id, edits: edits, expectedOwnership: self.session.profileOwnership ?? .guest
            )
        }
        step.correction = self.coordinator.latestCorrectionID(sessionID: session.id)
        self.dictionary.remember(step, of: session.id)
        self.take(session)
        return session
    }

    private func take(_ session: MeetingSession) {
        let rows = Dictionary(uniqueKeysWithValues: session.transcriptSegments.map { ($0.id, $0) })
        self.session = session
        self.saved = self.saved.map { $0.changing { row in
            guard let saved = rows[row.id], saved != row else { return false }
            row = saved
            return true
        } }
        // The page looks at the text as soon as it has the recording.
        self.refresh()
        self.accept(session)
    }

    /// Another short change of a recording, such as its new name, may be on its way to the disk.
    private func whenFree(_ work: () async throws -> MeetingSession) async throws -> MeetingSession {
        for _ in 0..<20 {
            do { return try await work() } catch MeetingCoordinatorError.activityInProgress { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        return try await work()
    }

    private static func message(for error: Error) -> String {
        switch error {
        case MeetingCoordinatorError.activityInProgress: AppLocalization.text("transcript.word.busy")
        case MeetingDomainError.staleTranscriptEdit, MeetingDomainError.segmentNotFound: AppLocalization.text("transcript.word.changed")
        default: AppLocalization.text(error.localizedDescription)
        }
    }

    // MARK: - Undo

    /// Takes back what the line speaks of.
    func undoNotice() {
        guard let step = self.notice?.step else { return }
        self.notice = nil
        self.enqueue { try await self.undo(step) }
    }

    /// Takes back the latest change of the recording, of any kind.
    func undoLatest() {
        // The keyboard undoes typing first.
        guard !self.isEditing else { return }
        // A dictionary that was turned on and changed nothing here is the latest step as well.
        if let step = self.notice?.step, step.correction == nil { return self.undoNotice() }
        self.notice = nil
        self.enqueue {
            guard let correction = self.coordinator.latestCorrectionID(sessionID: self.session.id) else { return }
            try await self.undo(Step(correction: correction))
        }
    }

    private func undo(_ step: Step) async throws {
        if let correction = step.correction {
            let session = try await self.whenFree {
                try await self.coordinator.undoTranscriptCorrection(
                    sessionID: self.session.id, expectedCorrection: correction, expectedOwnership: self.session.profileOwnership ?? .guest
                )
            }
            self.take(session)
        }
        try self.dictionary.undo(step, of: self.session.id)
    }
}

/// A correction made just before the account changes, even one still being typed, is a word learned and a text saved.
/// Both belong to the profile that is still open, so they are finished, or taken back together, before it closes.
extension MobileTranscriptWords: PrivateProfileTransitionSaving {
    func saveBeforePrivateProfileTransition() async { await self.finishEditing() }

    func prepareForPrivateProfileTransition() async throws { await self.settle() }
}

extension TranscriptWords {
    nonisolated init(_ paragraph: MeetingTranscriptExporter.DisplayParagraph) {
        self.init(text: paragraph.text, rows: paragraph.segments.map { Row(id: $0.id, text: $0.text, heard: $0.readableHeardText?.wrappedValue) })
    }
}

private extension MeetingTranscriptExporter.DisplayParagraph {
    /// The same paragraph with other rows, spoken by the same person. The closure tells whether it changed a row.
    nonisolated func changing(_ change: (inout MeetingTranscriptSegment) -> Bool) -> Self {
        var rows = self.segments, isChanged = false
        for index in rows.indices where change(&rows[index]) { isChanged = true }
        guard isChanged else { return self }
        var paragraph = Self(segments: rows, containsLegacySpeakerBridge: self.containsLegacySpeakerBridge, projectedSpeakerID: self.projectedSpeakerID)
        paragraph.projectedSpeakerRecord = self.projectedSpeakerRecord
        paragraph.projectedSpeakerIndex = self.projectedSpeakerIndex
        paragraph.showsSpeakerLabel = self.showsSpeakerLabel
        return paragraph
    }
}
