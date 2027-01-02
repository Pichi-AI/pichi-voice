@preconcurrency import AVFoundation
import Combine
import Foundation
import PichiGigaAM

/// One word cut from a saved recording, with a little of the speech around it.
nonisolated struct MobileRecordedWord: Sendable {
    /// The file part the word lies in. Its times do not change when others are added.
    let chunk: MeetingAudioChunkID
    let samples: [Float]
    /// Where `samples` begin in that part, and the word itself inside them.
    let start: Int
    let word: Range<Int>
}

/// Reads words out of the saved sound of one recording. A part is opened once, however many words are asked for.
nonisolated final class MobileRecordedWords {
    static let sampleRate = 16_000.0
    /// The features of a word depend on the sound beside it, which would otherwise begin with an edge nobody said.
    private static let context = 0.3
    private static let shortest = 0.12, longest = 3.0

    private let directory: URL
    private let origin: Double
    private let tracks: [MeetingAudioTrackID: [MeetingAudioChunk]]
    private var open: (id: MeetingAudioChunkID, sound: any MeetingSoundReading)?

    init(of session: MeetingSession, in directory: URL) {
        self.directory = directory
        self.origin = MeetingAnalysisManifest.presentationOrigin(of: session)
        self.tracks = Dictionary(session.audioTracks.map { ($0.id, $0.chunks.filter { $0.finalizationState == .finalized }) }, uniquingKeysWith: +)
    }

    /// Nil when the word has no saved sound of its own or lies across two parts.
    func word(from start: Double, to end: Double, in track: MeetingAudioTrackID) throws -> MobileRecordedWord? {
        guard (Self.shortest...Self.longest).contains(end - start), let chunk = self.tracks[track]?.first(where: {
            $0.presentationStart.seconds - self.origin <= start + 0.001 && end <= $0.presentationEnd.seconds - self.origin + 0.001
        }) else { return nil }
        if self.open?.id != chunk.id {
            self.open = try (chunk.id, chunk.storedSound.open(at: chunk.fileURL(relativeTo: self.directory)))
        }
        guard let sound = self.open?.sound else { return nil }
        let rate = sound.processingFormat.sampleRate, offset = chunk.presentationStart.seconds - self.origin
        guard rate > 0 else { return nil }
        // Whole frames of the features, so the word keeps its place among them.
        let from = (max(0, start - offset - Self.context) / GigaAMAcousticFeatures.frameDuration).rounded(.down) * GigaAMAcousticFeatures.frameDuration
        let first = AVAudioFramePosition((from * rate).rounded()), last = min(sound.length, AVAudioFramePosition(((end - offset + Self.context) * rate).rounded()))
        guard first < last, let buffer = AVAudioPCMBuffer(pcmFormat: sound.processingFormat, frameCapacity: AVAudioFrameCount(last - first)) else { return nil }
        sound.framePosition = first
        try sound.read(into: buffer, frameCount: buffer.frameCapacity)
        let samples = try AudioBufferConverter.monoSamples(from: buffer, targetSampleRate: Self.sampleRate).map { max(-1, min(1, $0)) }
        let lower = Int((max(0, start - offset - from) * Self.sampleRate).rounded())
        let upper = min(samples.count, Int(((end - offset - from) * Self.sampleRate).rounded()))
        guard lower < upper else { return nil }
        return MobileRecordedWord(chunk: chunk.id, samples: samples, start: Int((from * Self.sampleRate).rounded()), word: lower..<upper)
    }
}

/// Long work behind the text of a recording, done in portions. iPadOS ends an app in the background when one thread is busy
/// for more than 9 of 15 seconds, so after a portion the work rests twice as long as it took.
nonisolated struct MobileWorkPortions: Sendable {
    private let length: Duration
    private let rest: @Sendable (Duration) async -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    private var start: ContinuousClock.Instant

    init(
        length: Duration = .milliseconds(200), now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        rest: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.length = length
        self.rest = rest
        self.now = now
        self.start = now()
    }

    /// Asked before every small piece of the work. False when the work has to stop.
    mutating func next(while mayGoOn: @MainActor @Sendable () -> Bool) async -> Bool {
        let worked = self.start.duration(to: self.now())
        guard worked >= self.length else { return !Task.isCancelled }
        await self.rest(worked * 2)
        guard !Task.isCancelled, await mayGoOn() else { return false }
        self.start = self.now()
        return true
    }
}

/// How the person's own words sound in their recordings. A correction adds the word as it was said there, and later recordings are
/// searched for it once their text is finished. The samples lie in the store that the Mac app keeps its own in.
@MainActor final class MobileWordSounds {
    typealias Entry = SettingsStore.CustomDictionaryEntry

    /// One saved sample, enough to take it back.
    struct Sample: Equatable {
        let entry: Entry.ID
        let evidence: UUID
    }

    /// The features do not depend on the model that wrote the text, so a word learned beside one is known beside every other.
    nonisolated static let modelKey = GigaAMDictionaryAcoustics.modelKey(fingerprint: "recorded-word")

    /// Recordings whose text was changed after they were finished.
    static let corrected = PassthroughSubject<MeetingSession, Never>()

    private let store: PronunciationDictionaryStore
    private let portions: @Sendable () -> MobileWorkPortions
    /// Samples and words change one after another.
    private var queue: Task<Void, Never>?

    init(store: PronunciationDictionaryStore, portions: @escaping @Sendable () -> MobileWorkPortions = { .init() }) {
        self.store = store
        self.portions = portions
    }

    /// Whether the sound of this recording may be kept anywhere but in the recording itself.
    nonisolated static func canLearn(from session: MeetingSession, savesAudio: Bool) -> Bool {
        savesAudio && self.canListen(to: session)
    }

    /// Cleanup hides what was said, and its sound would tell it.
    nonisolated static func canListen(to session: MeetingSession) -> Bool {
        session.savesAudio && session.retention.audioDeletedAt == nil && session.piiRedactionEnabled != true
            && session.maskSavedVoices != true && session.hasFinalizedAudio
    }

    // MARK: - Learning

    /// Keeps the sound of these rows for the word. Nil when there is nothing to keep, which never stops the correction.
    func learn(
        _ entry: Entry, heard: String, from rows: [MeetingTranscriptSegment], of session: MeetingSession, in directory: URL
    ) async -> Sample? {
        guard let first = rows.first, let last = rows.last, rows.allSatisfy({ $0.sourceTrackID == first.sourceTrackID }) else { return nil }
        return await self.enqueue { store in
            guard let word = try MobileRecordedWords(of: session, in: directory)
                .word(from: first.start.seconds, to: last.end.seconds, in: first.sourceTrackID),
                let capture = try await GigaAMDictionaryAcoustics.enrollment(
                    samples: word.samples, modelKey: Self.modelKey, words: [], focalRange: word.word
                ) else { return nil }
            let evidence = DictionaryLearningAudioEvidence(
                recordingID: word.chunk, modelKey: Self.modelKey, observedText: heard, sourceWordRange: 0..<1,
                sourceSampleRange: word.start..<(word.start + word.samples.count), focalSampleRange: word.word, samples: word.samples
            )
            // The place may have been corrected to another word before.
            for profile in await store.profiles(modelKey: Self.modelKey) where profile.dictionaryEntryID != entry.id {
                for sample in profile.enrollments where sample.sourceRecordingID == word.chunk && sample.sourceFocalRange == evidence.sourceFocalRange {
                    try await store.removeSavedSample(sample, dictionaryEntryID: profile.dictionaryEntryID, expectedProfileLabel: profile.label)
                }
            }
            let id = UUID()
            let isNew = try await store.learnOriginalAudio(
                entryID: entry.id, label: entry.replacement, evidenceID: id, evidence: evidence, capture: capture,
                expectedRevision: store.revision(for: entry.id)
            )
            return isNew ? Sample(entry: entry.id, evidence: id) : nil
        }
    }

    func forget(_ sample: Sample) {
        self.change { store in
            for profile in await store.profiles(modelKey: Self.modelKey) where profile.dictionaryEntryID == sample.entry {
                for saved in profile.enrollments where saved.originalAudioID == sample.evidence {
                    try await store.removeSavedSample(saved, dictionaryEntryID: sample.entry, expectedProfileLabel: profile.label)
                }
            }
        }
    }

    /// A word that is gone takes its sound along, and a word spelled another way sounds as before.
    func follow(from before: [Entry], to after: [Entry]) {
        let kept = Dictionary(after.map { ($0.id, $0.replacement) }, uniquingKeysWith: { first, _ in first })
        let changes = before.filter { kept[$0.id] != $0.replacement }.map { (id: $0.id, label: kept[$0.id]) }
        guard !changes.isEmpty else { return }
        self.change { store in
            let known = await Set(store.allProfiles().map(\.dictionaryEntryID))
            for change in changes where known.contains(change.id) {
                if let label = change.label {
                    try await store.updateLabel(dictionaryEntryID: change.id, label: label)
                } else {
                    try await store.delete(dictionaryEntryID: change.id)
                }
            }
        }
    }

    /// Once everything asked for so far is on the disk.
    func settle() async { await self.queue?.value }

    private func change(_ work: @escaping @Sendable (PronunciationDictionaryStore) async throws -> Void) {
        let previous = self.queue, store = self.store
        self.queue = Task.detached(priority: .userInitiated) {
            await previous?.value
            // A sample that stays by mistake belongs to no word and is never matched.
            try? await work(store)
        }
    }

    private func enqueue<Value: Sendable>(_ work: @escaping @Sendable (PronunciationDictionaryStore) async throws -> Value?) async -> Value? {
        let previous = self.queue, store = self.store
        let task = Task.detached(priority: .userInitiated) { () -> Value? in
            await previous?.value
            return try? await work(store)
        }
        self.queue = Task { _ = await task.value }
        return await task.value
    }

    // MARK: - Recognizing

    /// The words of a finished recording that no list knows and that sound like one of the person's own. Nil when the work had
    /// to stop before the end.
    func edits(
        for session: MeetingSession, in directory: URL, words: [Entry], by dictionary: WordIndex,
        while mayGoOn: @escaping @MainActor @Sendable () -> Bool = { true }
    ) async -> [MeetingTranscriptWordEdit]? {
        guard !words.isEmpty, Self.canListen(to: session) else { return [] }
        await self.settle()
        let store = self.store, portions = self.portions
        return await Task.detached(priority: .utility) { () -> [MeetingTranscriptWordEdit]? in
            let known = await Self.known(words, in: store)
            guard !known.isEmpty else { return [] }
            var work = portions()
            guard let candidates = await Self.candidates(in: session, by: dictionary.prepared(), portions: &work, while: mayGoOn) else { return nil }
            let recording = MobileRecordedWords(of: session, in: directory)
            var edits: [MeetingTranscriptWordEdit] = []
            for (row, range, heard) in candidates {
                guard await work.next(while: mayGoOn) else { return nil }
                guard let word = try? recording.word(from: row.start.seconds, to: row.end.seconds, in: row.sourceTrackID),
                      let label = try? MobileWordSoundMatcher.label(in: word.samples, at: word.word, heard: heard, among: known)
                else { continue }
                edits.append(.init(segmentID: row.id, expectedText: row.text, text: row.text.replacingCharacters(in: range, with: label)))
            }
            return edits
        }.value
    }

    private nonisolated static func known(_ words: [Entry], in store: PronunciationDictionaryStore) async -> [MobileWordSoundMatcher.Known] {
        let labels = Dictionary(words.map { ($0.id, $0.replacement) }, uniquingKeysWith: { first, _ in first })
        var known: [MobileWordSoundMatcher.Known] = []
        for profile in await store.profiles(modelKey: self.modelKey) where labels[profile.dictionaryEntryID] == profile.label {
            var references: [GigaAMAcousticFeatures] = []
            for capture in PronunciationDictionaryStore.matchingEnrollments(profile.enrollments) {
                guard capture.extractorVersion == GigaAMAcousticFeatures.extractorVersion, let id = capture.inspectionID,
                      let frames = try? await store.inspection(for: id).frames.first, frames.hiddenSize == GigaAMAcousticFeatures.dimension,
                      let features = try? GigaAMAcousticFeatures(values: frames.values) else { continue }
                references.append(features)
            }
            guard !references.isEmpty else { continue }
            known.append(.init(label: profile.label, references: references, spellings: profile.enrollments.compactMap(\.observedText)))
        }
        return known
    }

    private typealias Candidate = (row: MeetingTranscriptSegment, range: Range<String.Index>, heard: String)

    /// Rows of one word that recognition did not know. What a person or the dictionary has written stays.
    private nonisolated static func candidates(
        in session: MeetingSession, by dictionary: WordDictionaryCorrector,
        portions work: inout MobileWorkPortions, while mayGoOn: @MainActor @Sendable () -> Bool
    ) async -> [Candidate]? {
        guard let texts = try? await MeetingTranscriptExporter.readingParagraphs(for: session).map(\.text) else { return [] }
        let isRussian = MobileWordDictionary.isRussian(texts, languageCode: session.languageCode)
        // The model may have chosen the language itself. Then the text tells which words are ordinary ones.
        let languageCode = isRussian || session.languageCode != "auto"
            ? session.languageCode : MeetingTitleLanguage.analyze(texts.joined(separator: " ")).languageCode
        var candidates: [Candidate] = [], unknown: [String: Bool] = [:]
        for row in session.transcriptSegments {
            guard await work.next(while: mayGoOn) else { return nil }
            guard row.nativePrecision == .word, row.heardText == nil, row.isUserTextEdited != true, row.containsPrivacyReplacement != true else { continue }
            let text = row.text, words = WordDictionaryCorrector.tokens(in: text)
            guard words.count == 1, let range = words.first, text[range].count > 1, text[range].allSatisfy(\.isLetter) else { continue }
            let heard = String(text[range])
            if unknown[heard] == nil {
                let isListed = dictionary.position(of: heard) != nil
                unknown[heard] = isListed ? false : await MobileWordDictionary.isUnknown(heard, isRussian: isRussian, languageCode: languageCode)
            }
            if unknown[heard] == true { candidates.append((row, range, heard)) }
        }
        return candidates
    }
}

/// Looks for the person's words by their sound in every recording that has just been finished, behind the text that is shown
/// already. A recording that begins meanwhile goes first.
@MainActor final class MobileSoundCorrections {
    private let coordinator: MeetingSessionCoordinator
    private let store: any MeetingSessionStoring
    private let dictionary: @MainActor () -> MobileWordDictionary
    /// Another recording has the device now.
    private let isBusy: @MainActor () -> Bool
    private var waiting: [MeetingSessionID] = []
    private var observation: AnyCancellable?
    private var work: Task<Void, Never>?

    init(
        coordinator: MeetingSessionCoordinator, store: any MeetingSessionStoring, dictionary: @escaping @MainActor () -> MobileWordDictionary,
        isBusy: (@MainActor () -> Bool)? = nil
    ) {
        self.isBusy = isBusy ?? { [weak coordinator] in coordinator?.ownsRecordingWork == true }
        self.coordinator = coordinator
        self.store = store
        self.dictionary = dictionary
        self.observation = coordinator.$state.scan((MeetingCoordinatorState.idle, MeetingCoordinatorState.idle)) { ($0.1, $1) }
            .sink { [weak self] previous, state in
                // The state arrives before the coordinator has let go of the recording.
                let id = Self.finished(from: previous, to: state)
                Task { @MainActor in self?.resume(with: id) }
            }
    }

    /// The recording whose text has just been finished. One read again at launch was finished long ago.
    static func finished(from previous: MeetingCoordinatorState, to state: MeetingCoordinatorState) -> MeetingSessionID? {
        guard case let .completed(id) = state, previous != state, previous != .idle else { return nil }
        return id
    }

    /// Once nothing is left to do for the recordings finished so far.
    func settle() async {
        await Task.yield()
        while let work = self.work { await work.value }
    }

    func resume(with id: MeetingSessionID? = nil) {
        if let id, !self.waiting.contains(id) { self.waiting.append(id) }
        guard self.work == nil, !self.waiting.isEmpty else { return }
        self.work = Task {
            while let id = self.waiting.first, await self.correct(id) { self.waiting.removeFirst() }
            self.work = nil
        }
    }

    /// False when another recording has the device now. Its end asks again.
    private func correct(_ id: MeetingSessionID) async -> Bool {
        for isLast in [false, true] {
            let dictionary = self.dictionary(), isBusy = self.isBusy
            guard !dictionary.words.isEmpty, let session = try? await self.store.load(id: id), session.state == .completed,
                  MobileWordSounds.canListen(to: session), let directory = try? await self.store.existingSessionDirectory(for: id) else { return true }
            guard let edits = await dictionary.correctBySound(session, directory: directory, while: { !isBusy() }) else { return false }
            guard !edits.isEmpty else { return true }
            do {
                return try await self.save(edits, in: session)
            } catch MeetingDomainError.staleTranscriptEdit where !isLast {
                // A person has changed one of these words meanwhile. The others are still worth a second look.
            } catch {
                // The recording is gone.
                return true
            }
        }
        return true
    }

    private func save(_ edits: [MeetingTranscriptWordEdit], in session: MeetingSession) async throws -> Bool {
        for _ in 0..<50 {
            do {
                let corrected = try await self.coordinator.correctTranscriptWords(
                    sessionID: session.id, edits: edits, expectedOwnership: session.profileOwnership ?? .guest
                )
                MobileWordSounds.corrected.send(corrected)
                return true
            } catch MeetingCoordinatorError.activityInProgress {
                if self.isBusy() { return false }
                // Another short change of the recording is on its way to the disk.
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        return true
    }
}
