import Combine
import Foundation
import UIKit

/// A ready-made dictionary: one of ours or a file the person loaded.
nonisolated struct MobileWordList: Identifiable, Hashable, Sendable {
    fileprivate static let ending = ".csv"

    /// The name of its file. A loaded file keeps its ending and so never meets one of ours.
    let id: String
    fileprivate let file: WordListFile

    var isLoaded: Bool { self.id.hasSuffix(Self.ending) }

    @MainActor var title: String { self.isLoaded ? String(self.id.dropLast(Self.ending.count)) : AppLocalization.text("dictionary.\(self.id)") }

    static func == (first: Self, second: Self) -> Bool { first.id == second.id }
    func hash(into hasher: inout Hasher) { hasher.combine(self.id) }
}

/// The words the app writes right in the open profile: the person's own ones and ready-made dictionaries.
/// Reading and indexing them happens once, off the main thread, when a recording or a tap first needs them.
@MainActor final class MobileWordDictionary: ObservableObject {
    typealias Entry = SettingsStore.CustomDictionaryEntry

    enum Failure: Error { case notAWord, alreadyThere }

    static var shared: MobileWordDictionary {
        PrivateProfileObjectCache.value(key: "MobileWordDictionary") {
            MobileWordDictionary(
                folder: PrivateProfileStorage.current.directory("Dictionaries"),
                settings: SettingsStore.shared.boundToCurrentPrivateProfile(),
                sounds: MobileWordSounds(store: .shared)
            )
        }
    }

    /// The person's own words, the newest first.
    @Published private(set) var words: [Entry]
    @Published private(set) var lists: [MobileWordList]
    @Published private(set) var enabled: Set<String>
    /// How many words a list holds, known once it has been read.
    @Published private(set) var counts: [String: Int] = [:]

    private let folder: URL
    private let settings: SettingsStore
    private let checkSpelling: (String, String) -> Bool
    let sounds: MobileWordSounds
    private var loading: Task<(name: String, file: WordDictionaryFile), Error>?

    /// What recordings are corrected by, and everything the app knows, to suggest from.
    private(set) var active = WordIndex()
    private(set) var everything = WordIndex()
    /// The ready-made part of both, which a new word of the person's own leaves as it is.
    private var enabledLists = WordIndex()
    private var allLists = WordIndex()

    /// What each recording can still take back, the latest last. It stays here because the page of a recording comes and goes.
    private var steps: [MeetingSessionID: [Step]] = [:]
    /// A page saves one edit at a time. Another page may confirm the word while that save is pending.
    /// Each pending lesson leaves here on commit or rollback.
    private var saving: [UUID: Lesson] = [:]

    init(folder: URL, settings: SettingsStore, checkSpelling: ((String, String) -> Bool)? = nil, sounds: MobileWordSounds? = nil) {
        self.sounds = sounds ?? MobileWordSounds(store: .init(fileURL: folder.appendingPathComponent("pronunciation-dictionary-v1.json")))
        self.checkSpelling = checkSpelling ?? Self.isOrdinary
        self.folder = folder
        self.settings = settings
        self.words = settings.customDictionaryEntries
        self.enabled = settings.enabledWordLists
        let loaded = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        self.lists = ["companies", "medicine", "office"].compactMap { name in
            Bundle.main.url(forResource: name, withExtension: "csv").map { MobileWordList(id: name, file: .init($0)) }
        } + loaded.filter { $0.lastPathComponent.hasSuffix(MobileWordList.ending) }.map { MobileWordList(id: $0.lastPathComponent, file: .init($0)) }
        self.arrangeLists()
    }

    private func arrangeLists() {
        self.lists.sort { ($0.isLoaded ? 1 : 0, $0.id.localizedLowercase) < ($1.isLoaded ? 1 : 0, $1.id.localizedLowercase) }
        let lists = self.lists, enabled = lists.filter { self.enabled.contains($0.id) }
        self.allLists = WordIndex { lists.flatMap(\.file.words) }
        self.enabledLists = enabled == lists ? self.allLists : WordIndex { enabled.flatMap(\.file.words) }
        self.arrangeWords()
    }

    private func arrangeWords() {
        let own = self.words.map { WordDictionaryFile.Word(text: $0.replacement, heardAs: $0.triggers) }
        self.everything = WordIndex(before: self.allLists) { own }
        self.active = self.enabledLists === self.allLists ? self.everything : WordIndex(before: self.enabledLists) { own }
    }

    // MARK: - Recordings

    /// Restores dictionary words in a finished recording. The dictionary stays as it is now, however
    /// long the recording takes. Nil when there is nothing to restore.
    func correction() -> MeetingProcessingPipeline.WordCorrection? {
        guard !self.words.isEmpty || self.lists.contains(where: { self.enabled.contains($0.id) }) else { return nil }
        let index = self.active
        return { turns, languageCode in
            let dictionary = index.value, isRussian = Self.isRussian(turns.map(\.text), languageCode: languageCode)
            return turns.map { turn in
                let corrections = dictionary.corrections(in: turn.text, isRussian: isRussian)
                return corrections.isEmpty ? nil : WordRowEdits.rows(turn.rows, readAs: turn.text, applying: corrections)
            }
        }
    }

    /// Writes the words of a phrase right. What was heard lately tells its language, and the last word of an unfinished
    /// phrase may be only the beginning of one.
    typealias LiveCorrection = @Sendable (_ phrase: String, _ lately: [String], _ isUnfinished: Bool) -> String

    /// Does that for a phrase that came in rows, often one for every word. Each row keeps its part, and one whose word
    /// was joined to the word before is empty.
    typealias LiveRowCorrection = @Sendable (_ rows: [String], _ phrase: String, _ lately: [String], _ isUnfinished: Bool) -> [String]

    /// The same for a recording that is still being heard, ready once the dictionaries have been read.
    func liveCorrection(languageCode: String) -> Task<LiveCorrection, Never>? {
        self.live { dictionary in
            { phrase, lately, isUnfinished in
                dictionary.corrected(phrase, isRussian: Self.isRussian(lately + [phrase], languageCode: languageCode), isUnfinished: isUnfinished)
            }
        }
    }

    func liveRowCorrection(languageCode: String) -> Task<LiveRowCorrection, Never>? {
        self.live { dictionary in
            { rows, phrase, lately, isUnfinished in
                let isRussian = Self.isRussian(lately + [phrase], languageCode: languageCode)
                let corrections = dictionary.corrections(in: phrase, isRussian: isRussian, isUnfinished: isUnfinished)
                return corrections.isEmpty ? rows : WordRowEdits.rows(rows, readAs: phrase, applying: corrections) ?? rows
            }
        }
    }

    private func live<Correction: Sendable>(_ correction: @escaping @Sendable (WordDictionaryCorrector) -> Correction) -> Task<Correction, Never>? {
        guard self.hasWords else { return nil }
        let index = self.active
        return Task.detached(priority: .userInitiated) { await correction(index.prepared()) }
    }

    private var hasWords: Bool { !self.words.isEmpty || self.lists.contains { self.enabled.contains($0.id) } }

    /// The language of a recording, given its turns or paragraphs. A short answer alone does not tell it, and the first
    /// forty in Cyrillic letters tell it as well as an hour of them. A talk may begin in another language.
    nonisolated static func isRussian(_ texts: [String], languageCode: String) -> Bool {
        self.isRussian(texts.lazy.filter { $0.unicodeScalars.contains(where: self.isCyrillic) }.prefix(40).joined(separator: " "), languageCode: languageCode)
    }

    private nonisolated static func isCyrillic(_ letter: Unicode.Scalar) -> Bool { ("\u{0400}"..."\u{052F}").contains(letter) }

    /// Sounds, case endings and the list of existing words are Russian. When the model chose the language
    /// itself, the words of the text tell.
    nonisolated static func isRussian(_ text: String, languageCode: String) -> Bool {
        if languageCode.hasPrefix("ru") { return true }
        guard languageCode == "auto" else { return false }
        func isForeign(_ letter: Unicode.Scalar) -> Bool { self.isCyrillic(letter) && !("а"..."я").contains(letter) && letter != "ё" }
        let words = WordDictionaryCorrector.tokens(in: text).map { text[$0].lowercased() }.filter { $0.unicodeScalars.contains(where: self.isCyrillic) }
        // Related languages share many words with Russian and give themselves away by letters such as "і".
        guard !words.isEmpty, words.filter({ $0.unicodeScalars.contains(where: isForeign) }).count * 4 < words.count else { return false }
        return words.filter { WordDictionaryCorrector.kind($0) != nil }.count * 2 >= words.count
    }

    // MARK: - Learning

    nonisolated struct Place: Hashable, Sendable {
        let recording: MeetingSessionID
        let row: MeetingTranscriptSegmentID
        let offset: Int
    }

    /// Several places can teach one spelling or rule. Only the last one to go may forget it.
    struct Learned: Equatable {
        let spelling: String
        var isNew = false
        // The same word may occur twice in one edit with different mishearings.
        var triggers = Set<String>()
        // A place that is no longer undoable keeps what it confirmed.
        var keepWord = false
        var keepTriggers = Set<String>()

        mutating func keep(_ other: Learned) {
            guard self.spelling == other.spelling else { return }
            self.keepWord = true
            self.keepTriggers.formUnion(other.triggers)
        }
    }

    /// What a correction left in the dictionary, told under the text. Nothing is passed over in silence.
    enum Outcome: Equatable {
        /// The word and what recognition wrote for it.
        case saved
        /// The word alone. What recognition wrote is right in other places.
        case savedWithout(heard: String)
        case known
        case ordinary
        /// A number, a unit or a long phrase.
        case unsuitable
        case failed
    }

    /// What one correction taught, to take it back together with the correction.
    struct Lesson: Equatable {
        let id = UUID()
        let words: [String]
        /// Nil when a recognized word was only put back.
        let outcome: Outcome?
        fileprivate let correction: WordDictionaryLearning.Correction
        let place: Place?
        let spelling: String
        var learned: [Entry.ID: Learned]
        /// The person's words before anything was corrected in this place, before this correction and after it.
        fileprivate let start: [Entry]
        fileprivate let before: [Entry]
        fileprivate let after: [Entry]
    }

    /// Everything one undo takes back.
    struct Step: Equatable {
        /// The change of the recording.
        var correction: UUID?
        var lesson: Lesson?
        /// Where the text has changed.
        var rows: Set<MeetingTranscriptSegmentID> = []
        /// A dictionary that was turned on.
        var list: MobileWordList?
        /// The sound that was saved with the word.
        var sample: MobileWordSounds.Sample?
    }

    /// Correcting the same place again replaces what it has taught, so a slip or a wrong suggestion leaves no trace.
    /// What was heard tells the place in its row. When the recording has forgotten that, the correction that wrote the
    /// word shown there remembers.
    func learn(
        _ correction: WordDictionaryLearning.Correction, in place: Place?, isHeardForgotten: Bool = false, isOnlyOneInRow: Bool = false,
        languageCode: String, isRussian: Bool
    ) async -> Lesson? {
        let index = self.everything, prepared = await index.prepared(), enabled = await self.active.prepared()
        guard index === self.everything else {
            return await self.learn(
                correction,
                in: place,
                isHeardForgotten: isHeardForgotten,
                isOnlyOneInRow: isOnlyOneInRow,
                languageCode: languageCode,
                isRussian: isRussian
            )
        }
        let before = self.words, shown = correction.shown
        var correction = correction, start = before, dictionary = prepared, active = enabled
        func restate(heard: String, shown: String) {
            correction = .init(heard: heard, shown: shown, written: correction.written, startsSentence: correction.startsSentence)
        }
        var place = place
        if let target = place, let history = self.steps[target.recording] {
            let key = WordDictionaryIndex.folded(shown)
            // The app may have written the word alone in another row, without the dose beside it.
            func wrote(_ lesson: Lesson) -> Bool {
                WordDictionaryIndex.folded(lesson.correction.written) == key || WordDictionaryIndex.folded(lesson.spelling) == key
            }
            if isHeardForgotten {
                var seen = Set<Place>()
                let writer = history.last { step in
                    guard let lesson = step.lesson, let at = lesson.place, seen.insert(at).inserted else { return false }
                    return (isOnlyOneInRow || at == target) && step.rows.contains(target.row) && wrote(lesson)
                }
                if let lesson = writer?.lesson {
                    restate(heard: lesson.correction.heard, shown: shown)
                    if lesson.place?.row == target.row { place = lesson.place }
                }
            }
            if let last = history.last(where: { $0.lesson?.place == place })?.lesson, wrote(last), last.correction.heard == correction.heard {
                restate(heard: last.correction.heard, shown: last.correction.shown)
                start = self.takingBack(last, to: last.start, except: place)
                if start != before { (dictionary, active) = (prepared.replacingOwn(start), enabled.replacingOwn(start)) }
            }
        }
        var taught = correction
        // A word that is put back is kept from the one it replaces.
        if correction.isPutBack { taught.shown = shown }
        var confirmations: [Entry.ID: Learned] = [:]
        func confirmed(_ entry: Entry, trigger: String?) {
            var part = confirmations[entry.id] ?? Learned(spelling: entry.replacement)
            if part.spelling != entry.replacement { part = Learned(spelling: entry.replacement) }
            if let trigger { part.triggers.insert(WordDictionaryIndex.folded(trigger)) }
            confirmations[entry.id] = part
        }
        func isOrdinary(_ word: String) -> Bool {
            if isRussian, WordSounds(word)?.script == .cyrillic { return WordDictionaryCorrector.kind(word) == .word }
            return self.checkSpelling(word, languageCode)
        }
        let (after, words) = WordDictionaryLearning.learn(
            taught, into: start, from: dictionary, active: active, confirmed: confirmed, isOrdinary: isOrdinary
        )
        guard after == before || (try? self.save(after)) != nil else { return nil }
        let spelling = WordDictionaryLearning.said(correction.written, as: correction.heard)
        func outcome() -> Outcome? {
            if taught.isPutBack { return nil }
            if !words.isEmpty {
                if after == before { return .known }
                return confirmations.values.contains { !$0.triggers.isEmpty } ? .saved : .savedWithout(heard: correction.heard)
            }
            if dictionary.position(of: spelling) != nil { return .known }
            let parts = WordDictionaryCorrector.tokens(in: spelling).map { String(spelling[$0]) }
            return !parts.isEmpty && parts.allSatisfy(isOrdinary) ? .ordinary : .unsuitable
        }
        let lesson = Lesson(
            words: after == before ? [] : words,
            outcome: outcome(),
            correction: correction,
            place: place,
            spelling: spelling,
            learned: self.learned(confirmations, from: start, to: after),
            start: start,
            before: before,
            after: after
        )
        if place != nil, !lesson.learned.isEmpty { self.saving[lesson.id] = lesson }
        return lesson
    }

    /// Read only the latest lesson of each place. Older ones belong to undo, even when their spelling matches.
    private func forEachPlace(_ visit: (MeetingSessionID, Int, Lesson) -> Void) {
        for (recording, history) in self.steps {
            var visited = Set<Place>()
            for index in history.indices.reversed() {
                guard let lesson = history[index].lesson, let place = lesson.place, visited.insert(place).inserted else { continue }
                visit(recording, index, lesson)
            }
        }
    }

    private func forEachConfirmation(_ visit: (Lesson) -> Void) {
        self.forEachPlace { _, _, lesson in visit(lesson) }
        self.saving.values.forEach(visit)
    }

    /// Track just the words and rules made here or still owned by another undoable edit.
    private func learned(_ parts: [Entry.ID: Learned], from start: [Entry], to after: [Entry]) -> [Entry.ID: Learned] {
        var result: [Entry.ID: Learned] = [:]
        for (id, part) in parts {
            guard let word = after.first(where: { $0.id == id && $0.replacement == part.spelling }) else { continue }
            let old = start.first { $0.id == id }
            var learned = Learned(spelling: part.spelling, isNew: old == nil)
            let confirmed = part.triggers.intersection(word.triggers.map(WordDictionaryIndex.folded))
            learned.triggers = confirmed.subtracting((old?.triggers ?? []).map(WordDictionaryIndex.folded))
            if old?.replacement == part.spelling {
                self.forEachConfirmation { other in
                    guard let previous = other.learned[id], previous.spelling == part.spelling else { return }
                    if previous.isNew, !previous.keepWord { learned.isNew = true }
                    learned.triggers.formUnion(confirmed.intersection(previous.triggers).subtracting(previous.keepTriggers))
                }
            }
            if learned.isNew || !learned.triggers.isEmpty { result[id] = learned }
        }
        return result
    }

    /// Kept as long as the recording itself can take the change back.
    func remember(_ step: Step, of recording: MeetingSessionID) {
        var step = step
        if let lesson = step.lesson, let pending = self.saving.removeValue(forKey: lesson.id) { step.lesson = pending }
        self.steps[recording, default: []].append(step)
        if self.steps[recording, default: []].count > MeetingSessionCoordinator.correctionUndoStackCap,
           let expired = self.steps[recording]?.removeFirst().lesson, !expired.learned.isEmpty,
           self.steps[recording]?.contains(where: { $0.lesson?.place == expired.place }) == false {
            // Only the remaining undo steps need this information. No separate history survives the cap.
            for (id, learned) in expired.learned {
                for (session, history) in self.steps {
                    for index in history.indices where history[index].lesson?.learned[id] != nil {
                        self.steps[session]?[index].lesson?.learned[id]?.keep(learned)
                    }
                }
                for (key, pending) in self.saving where pending.learned[id] != nil {
                    self.saving[key]?.learned[id]?.keep(learned)
                }
            }
        }
        // The checker may have marked the first occurrence ordinary. It confirmed the spelling alone.
        guard let lesson = step.lesson else { return }
        for (id, learned) in lesson.learned where learned.isNew && !lesson.start.contains(where: { $0.id == id }) {
            self.forEachPlace { session, index, earlier in
                guard earlier.learned.isEmpty, earlier.spelling == learned.spelling, earlier.correction.heard == lesson.correction.heard,
                      !earlier.after.contains(where: { $0.replacement == learned.spelling }) else { return }
                self.steps[session]?[index].lesson?.learned[id] = Learned(spelling: learned.spelling, isNew: true)
            }
        }
    }

    /// The sound is saved after the text, and one undo takes back both.
    func remember(_ sample: MobileWordSounds.Sample, with correction: UUID?, of recording: MeetingSessionID) {
        guard let index = self.steps[recording]?.lastIndex(where: { $0.correction == correction }) else { return self.sounds.forget(sample) }
        self.steps[recording]?[index].sample = sample
    }

    /// Resolve the step after the coordinator has undone its exact correction. A notice may
    /// predate a confirmation elsewhere, so read the current lesson even when the notice supplied it.
    func undo(_ step: Step, of recording: MeetingSessionID) throws {
        var step = step
        if let correction = step.correction, let index = self.steps[recording]?.lastIndex(where: { $0.correction == correction }) {
            step = self.steps[recording]?.remove(at: index) ?? step
            if self.steps[recording]?.isEmpty == true { self.steps[recording] = nil }
        }
        if let lesson = step.lesson {
            let words = self.takingBack(lesson, to: lesson.before, except: nil)
            if words != self.words { try self.save(words) }
        }
        if let sample = step.sample { self.sounds.forget(sample) }
        if let list = step.list { try self.setEnabled(list, false) }
    }

    /// An uncommitted correction has no place in the undo history.
    func undo(_ lesson: Lesson) {
        let lesson = self.saving.removeValue(forKey: lesson.id) ?? lesson
        let words = self.takingBack(lesson, to: lesson.before, except: nil)
        if words != self.words { try? self.save(words) }
    }

    /// A second confirmation may not have changed the dictionary at all. Keep the word and each
    /// of its mishearings only while another place still confirms them, regardless of undo order.
    private func takingBack(_ lesson: Lesson, to before: [Entry], except place: Place?) -> [Entry] {
        var words = self.words(takingBack: lesson.after, to: before)
        guard !lesson.learned.isEmpty else { return words }
        for (index, current) in self.words.enumerated() {
            let id = current.id
            guard let part = lesson.learned[id], current.replacement == part.spelling else { continue }
            var learned = part
            self.forEachConfirmation { other in
                if other.place != place, let confirmed = other.learned[id] { learned.keep(confirmed) }
            }
            var word = words.first(where: { $0.id == id }) ?? current
            guard word.replacement == current.replacement else { continue }
            let remove = learned.triggers.subtracting(learned.keepTriggers)
            word.triggers.removeAll { remove.contains(WordDictionaryIndex.folded($0)) }
            var present = Set(word.triggers.map(WordDictionaryIndex.folded))
            for (position, trigger) in current.triggers.enumerated() {
                let key = WordDictionaryIndex.folded(trigger)
                if learned.keepTriggers.contains(key), present.insert(key).inserted {
                    word.triggers.insert(trigger, at: min(position, word.triggers.count))
                }
            }
            if !learned.keepWord, learned.isNew, word.triggers.isEmpty {
                words.removeAll { $0.id == id }
            } else if let old = words.firstIndex(where: { $0.id == id }) {
                words[old] = word
            } else if learned.keepWord {
                words.insert(word, at: min(index, words.count))
            }
        }
        return words
    }

    /// The words as they were before a change of some of them. Whatever has changed since then stays: a word with
    /// another mishearing or name loses only the mishearing that this change gave it.
    private func words(takingBack after: [Entry], to before: [Entry]) -> [Entry] {
        guard self.words != after else { return before }
        func byID(_ words: some Sequence<Entry>) -> [Entry.ID: Entry] { Dictionary(words.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }
        let former = byID(before), changed = byID(Set(after).subtracting(before))
        let words = self.words.compactMap { word -> Entry? in
            guard let taught = changed[word.id] else { return word }
            guard word != taught else { return former[word.id] }
            let own = former[word.id]?.triggers ?? []
            var word = word
            word.triggers.removeAll { taught.triggers.contains($0) && !own.contains($0) }
            return word
        }
        let known = Set(words.map { WordDictionaryIndex.folded($0.replacement) }), kept = Set(after.map(\.id))
        return before.filter { !kept.contains($0.id) && !known.contains(WordDictionaryIndex.folded($0.replacement)) } + words
    }

    /// An ordinary word is right in other recordings, whatever it was taken for in this one. So is a word
    /// that nothing on this device can check.
    private static func isOrdinary(_ word: String, languageCode: String) -> Bool {
        self.isRight(word, in: UITextChecker.availableLanguages.filter { $0.hasPrefix("en") || $0.hasPrefix(languageCode) })
    }

    private static func isRight(_ word: String, in languages: [String]) -> Bool {
        guard !languages.isEmpty, word.allSatisfy({ $0.isLetter || "-'’".contains($0) }) else { return true }
        let range = NSRange(location: 0, length: word.utf16.count), checker = UITextChecker()
        return languages.contains { language in
            checker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0, wrap: false, language: language).location == NSNotFound
        }
    }

    /// Whether nothing on this device knows the word, whatever its capitals. Only Russian has a list of existing words, so
    /// a Cyrillic word of another language is never unknown.
    nonisolated static func isUnknown(_ word: String, isRussian: Bool, languageCode: String) async -> Bool {
        let lowercased = word.lowercased()
        guard isRussian || !word.unicodeScalars.contains(where: self.isCyrillic) else { return false }
        if WordSounds(word)?.script == .cyrillic {
            return WordDictionaryCorrector.kind(word) == nil && WordDictionaryCorrector.kind(lowercased) == nil
        }
        // The checker accepts everything written in capitals or with letters of two alphabets.
        if WordSounds.respelled(lowercased) != nil { return true }
        guard await !self.isOrdinary(lowercased, languageCode: languageCode) else { return false }
        // German writes ordinary words with a capital, and for some languages this device has no checker at all.
        if isRussian || languageCode.hasPrefix("en") { return true }
        return await !self.isRight(word, in: UITextChecker.availableLanguages.filter { $0.hasPrefix(languageCode) })
    }

    // MARK: - Sound

    /// Keeps the sound of a correction for the word it taught. Nil when the word has no entry or its sound may not be kept.
    func keepSound(_ lesson: Lesson, of rows: [MeetingTranscriptSegment], in session: MeetingSession, directory: URL?) async -> MobileWordSounds.Sample? {
        guard let directory, !rows.isEmpty, MobileWordSounds.canLearn(from: session, savesAudio: self.settings.meetingSaveAudio) else { return nil }
        let key = WordDictionaryIndex.folded(lesson.spelling)
        guard let entry = self.words.first(where: { WordDictionaryIndex.folded($0.replacement) == key }) else { return nil }
        return await self.sounds.learn(entry, heard: lesson.correction.heard, from: rows, of: session, in: directory)
    }

    /// Finds the person's words by their sound in a recording that has just been finished. Its text is there already.
    /// Nil when it had to stop before the end.
    func correctBySound(
        _ session: MeetingSession, directory: URL, while mayGoOn: @escaping @MainActor @Sendable () -> Bool = { true }
    ) async -> [MeetingTranscriptWordEdit]? {
        await self.sounds.edits(for: session, in: directory, words: self.words, by: self.active, while: mayGoOn)
    }

    /// A dictionary that is off and knows the word: the moment to offer it.
    func listToOffer(for word: String) async -> MobileWordList? {
        let index = await self.everything.prepared()
        guard let position = index.position(of: word) else { return nil }
        let text = index.words[position].text, lists = self.lists.filter { !self.enabled.contains($0.id) }
        return await Task.detached { lists.first { $0.file.words.contains { $0.text == text } } }.value
    }

    // MARK: - Settings

    func add(_ text: String) throws {
        let word = try self.checked(text)
        try self.save([Entry(triggers: [], replacement: word)] + self.words)
    }

    func change(_ id: UUID, to text: String) throws {
        guard let index = self.words.firstIndex(where: { $0.id == id }) else { return }
        var words = self.words
        words[index].replacement = try self.checked(text, besides: id)
        try self.save(words)
    }

    func remove(_ id: UUID) throws { try self.save(self.words.filter { $0.id != id }) }

    private func checked(_ text: String, besides id: UUID? = nil) throws -> String {
        guard let word = WordDictionaryFile(words: [.init(text: text)]).words.first?.text else { throw Failure.notAWord }
        let key = WordDictionaryIndex.folded(word)
        guard !self.words.contains(where: { $0.id != id && WordDictionaryIndex.folded($0.replacement) == key }) else { throw Failure.alreadyThere }
        return word
    }

    private func save(_ words: [Entry]) throws {
        try self.settings.requireDictionaryAdmission()
        let before = self.words
        self.settings.customDictionaryEntries = words
        self.words = words
        self.sounds.follow(from: before, to: words)
        self.arrangeWords()
    }

    func setEnabled(_ list: MobileWordList, _ isEnabled: Bool) throws {
        try self.settings.requireDictionaryAdmission()
        if isEnabled { self.enabled.insert(list.id) } else { self.enabled.remove(list.id) }
        self.settings.enabledWordLists = self.enabled
        self.arrangeLists()
    }

    func count() async {
        let lists = self.lists
        let counts = await Task.detached(priority: .userInitiated) { lists.map { ($0.id, $0.file.words.count) } }.value
        self.counts = Dictionary(uniqueKeysWithValues: counts)
    }

    /// The words of a dictionary as they are written, in alphabetical order.
    func words(of list: MobileWordList) async -> [String] {
        await Task.detached(priority: .userInitiated) {
            Set(list.file.words.map(\.text)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }.value
    }

    /// Loads a dictionary and turns it on. A file with the same name replaces the one loaded before.
    func load(_ url: URL) async throws -> (list: MobileWordList, count: Int) {
        try self.settings.requireDictionaryAdmission()
        self.loading?.cancel()
        let folder = self.folder, lists = self.lists
        // The file may still be in the cloud. The coordinator stops waiting for it from any thread.
        nonisolated(unsafe) let coordinator = NSFileCoordinator()
        let task = Task.detached(priority: .userInitiated) {
            // A recording keeps the words it began with, even those of the file that is replaced now.
            for list in lists where list.isLoaded { _ = list.file.words }
            return try await withTaskCancellationHandler { try WordListFile.copy(url, into: folder, by: coordinator) } onCancel: { coordinator.cancel() }
        }
        self.loading = task
        let (name, file) = try await task.value
        let list = MobileWordList(id: name, file: .init(folder.appendingPathComponent(name), words: file.words))
        self.lists.removeAll { $0 == list }
        self.lists.append(list)
        try self.setEnabled(list, true)
        await self.count()
        return (list, file.words.count)
    }

    func remove(_ list: MobileWordList) throws {
        guard list.isLoaded else { return }
        try self.settings.requireDictionaryAdmission()
        // A recording keeps the words it began with. The page has counted them, so they have been read by now.
        _ = list.file.words
        try FileManager.default.removeItem(at: list.file.url)
        self.lists.removeAll { $0 == list }
        try self.setEnabled(list, false)
    }

    /// A file still being read belongs to the profile that is closing.
    func prepareForProfileTransition() async {
        self.loading?.cancel()
        _ = await self.loading?.result
    }
}

// MARK: - Storage

private extension SettingsStore {
    private static let enabledWordListsKey = "EnabledWordDictionaries"

    var enabledWordLists: Set<String> {
        get { Set(self.defaults.stringArray(forKey: Self.enabledWordListsKey) ?? []) }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.sorted(), forKey: Self.enabledWordListsKey)
        }
    }
}

/// A dictionary on disk. It is read once, and whoever holds it keeps its words when the file is replaced or removed.
private final nonisolated class WordListFile: @unchecked Sendable {
    let url: URL
    private let lock = NSLock()
    private var known: [WordDictionaryFile.Word]?

    init(_ url: URL, words: [WordDictionaryFile.Word]? = nil) {
        self.url = url
        self.known = words
    }

    var words: [WordDictionaryFile.Word] {
        self.lock.withLock {
            if let known = self.known { return known }
            // A file that cannot be read now may be readable later, so the failure is not remembered.
            guard let file = try? WordDictionaryFile(data: Data(contentsOf: self.url)) else { return [] }
            self.known = file.words
            return file.words
        }
    }

    /// Checks a file from outside and keeps its words in our own format, so that it always reads back.
    static func copy(_ url: URL, into folder: URL, by coordinator: NSFileCoordinator) throws -> (name: String, file: WordDictionaryFile) {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        var data: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown)), failure: NSError?
        // Coordinated reading brings a file from iCloud first.
        coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &failure) { url in
            data = Result {
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= WordDictionaryFile.maximumBytes else { throw WordDictionaryFile.Failure.tooLarge }
                return try Data(contentsOf: url)
            }
        }
        try Task.checkCancellation()
        if let failure { throw failure }
        let name = Self.title(of: url) + MobileWordList.ending, written = try WordDictionaryFile(data: data.get()).data()
        // What cannot be read again would be a dictionary without words.
        let file = try WordDictionaryFile(data: written)
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let copy = folder.appendingPathComponent(name)
        try written.write(to: copy, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
        return (name, file)
    }

    /// The name the person gave the file, short enough to be a file name again.
    private static func title(of url: URL) -> String {
        var title = url.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines))
        while title.utf8.count > 200 { title.removeLast() }
        return title.isEmpty ? "Dictionary" : title
    }
}

/// A dictionary that is read and indexed when it is first needed, once.
final nonisolated class WordIndex: @unchecked Sendable {
    private let lock = NSLock()
    /// Whoever needs the words while they are read waits without holding one of the few threads that all tasks share.
    private let reading = DispatchQueue(label: "ai.pichi.voice.word-index", qos: .userInitiated)
    private let words: @Sendable () -> [WordDictionaryFile.Word]
    private let other: WordIndex?
    private var built: WordDictionaryCorrector?

    /// These words go before those of the other index, which is built once for all who share it.
    init(before other: WordIndex? = nil, _ words: @escaping @Sendable () -> [WordDictionaryFile.Word] = { [] }) {
        self.other = other
        self.words = words
    }

    /// Takes a moment for a large dictionary, so a task asks for the prepared one and nobody asks on the main thread.
    var value: WordDictionaryCorrector {
        self.lock.withLock {
            let value = self.built ?? self.other.map { WordDictionaryCorrector(words: self.words(), before: $0.value) }
                ?? WordDictionaryCorrector(words: self.words())
            self.built = value
            return value
        }
    }

    func prepared() async -> WordDictionaryCorrector {
        await withCheckedContinuation { ready in self.reading.async { ready.resume(returning: self.value) } }
    }
}
