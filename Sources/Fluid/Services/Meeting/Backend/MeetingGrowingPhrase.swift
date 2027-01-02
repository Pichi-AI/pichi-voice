import Foundation

/// One phrase that is recognized several times while it grows.
///
/// A pass over the whole phrase takes longer the longer the phrase is, and every new word waits
/// for it. On a slow device this type gives the recognizer only the last seconds of a long
/// phrase and joins the result with the text that is already known. Such drafts are never saved:
/// when sentences are over, they are recognized once more from their beginning, together with
/// the speech around them, and what follows them is recognized the same way at the end.
nonisolated struct MeetingGrowingPhrase: Sendable {
    typealias Pass = (result: ASRTranscriptionResult, words: [ASRWordTiming])

    private static let sampleRate = 16_000.0
    /// Shorter passes stay whole: nobody notices them.
    static let quickPass: TimeInterval = 0.35
    /// Known speech that the next draft hears again.
    private static let overlap: ClosedRange<TimeInterval> = 1.5...3
    /// The end of a recording that holds hardly more than a part of a word.
    private static let shortUpdate: TimeInterval = 0.5
    /// The pause that ends a phrase. No word is new when only this much was added.
    private static let pause = 12_288
    /// The same word may move by a few frames between two passes.
    private static let drift: TimeInterval = 0.3
    /// Sentences are finished once they last this long and enough was heard after them.
    private static let finishedLength: TimeInterval = 7
    /// Finished speech that is heard again for the words after it. In replays of quick talk
    /// three seconds were not enough: more words changed than between two whole passes.
    private static let heardBefore: ClosedRange<TimeInterval> = 4...5

    /// The words of finished sentences. They do not change any more.
    private var finished: [ASRWordTiming] = []
    /// Where the unfinished part begins, and its words so far.
    private var unfinished = 0
    private var known: [ASRWordTiming] = []
    private var heard = 0
    /// Where the next pass begins.
    private var start = 0
    private var staysWhole = false
    private var costPerSecond = 0.0
    /// Seconds of the last pass that did not finish a sentence.
    private var usualPass: TimeInterval = 0
    private(set) var lastPassSeconds: TimeInterval = 0
    /// Where the last pass began.
    private(set) var heardFrom = 0
    /// The last pass heard only the end of the unfinished part.
    private(set) var isDrafted = false
    /// Only a length. The window already owns this PCM until the final pass has joined.
    private var deferredPrefix: Int?

    /// New samples needed before the next pass.
    func samplesBeforeNextPass(_ policy: MeetingGrowingPhrasePolicy) -> Int {
        let wait = min(policy.wait.upperBound, max(policy.wait.lowerBound, policy.rest * self.usualPass))
        return Int((wait * Self.sampleRate).rounded())
    }

    /// While a pass slower than real time runs, enough new speech can arrive to trigger
    /// another pass immediately. Let the screen wait for this window's definitive text.
    /// Compare with the audio actually heard, which may be just the end of the phrase.
    func allowsDraft(
        _ policy: MeetingGrowingPhrasePolicy, endingRecording: Bool, samples: [Float] = [],
        isRead: @autoclosure () -> Bool
    ) -> Bool {
        guard policy.hearsOnlyTheEnd else { return true }
        // A short update just after a whole pass can go straight to the definitive text.
        // After a tail draft, keep the early last word unless all of that time
        // was quiet. A sentence join needs its boundaries even when the room is quiet.
        if endingRecording, policy == .screen, !self.known.isEmpty {
            let interval = Int(Self.shortUpdate * Self.sampleRate)
            let added = samples.count - self.heard
            if added > 0, added < interval {
                if !self.isDrafted { return isRead() }
                if self.finished.isEmpty, samples.count >= interval,
                   ShortAudioSilenceAssessment.assess(samples.suffix(interval)).shouldSkipTranscription {
                    return isRead()
                }
            }
        }
        let heardSeconds = Double(self.heard - self.heardFrom) / Self.sampleRate
        // After Stop a quick device first shows the last words, a slow one only the definitive text.
        // A reader can join between any two updates, also at the calm pace of a hot device.
        return ((!endingRecording || policy.rest > 0) && self.lastPassSeconds <= heardSeconds) || isRead()
    }

    private func finishesSentence(_ policy: MeetingGrowingPhrasePolicy) -> Bool {
        self.start > self.unfinished && self.lastFinishedWord(heard: self.heard, after: policy.heardAfter) != nil
    }

    /// Only a pass from zero can be recovered from its length. A tail draft may
    /// discover a sentence boundary that makes the following pass worth saving.
    mutating func deferScreenPass(at sampleCount: Int) -> Bool {
        guard self.start == 0 else { return false }
        // Later deltas can arrive well before another pass would have finished.
        // Keep the first due prefix instead of moving it up to the rejected final.
        if self.deferredPrefix == nil { self.deferredPrefix = sampleCount }
        return true
    }

    /// After an empty final, shorten the sealed window in place to the one remaining
    /// candidate. Even on failure it still contains the entire accepted prefix.
    func recoverPrefix(
        in samples: inout [Float], after accepted: Int, with transcribe: ([Float]) async throws -> Pass
    ) async throws -> Pass? {
        guard let count = self.deferredPrefix, accepted < count, count < samples.count else { return nil }
        try Task.checkCancellation()
        samples.removeSubrange(count..<samples.count)
        do {
            let pass = try await transcribe(samples)
            try Task.checkCancellation()
            guard !pass.result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return pass
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    /// Recognizes the phrase as far as it has been spoken and returns its complete text.
    /// When the last pass over a long phrase takes a while, `draft` gets the last words first.
    /// A recording can end in the middle of a word, not only after the pause that ends a phrase.
    mutating func recognize(
        _ samples: [Float], isFinal: Bool, policy: MeetingGrowingPhrasePolicy, wantsDraft: Bool,
        endsRecording: Bool = false,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        draft: (Pass) async throws -> Void = { _ in },
        with transcribe: ([Float]) async throws -> Pass
    ) async throws -> Pass {
        // A whole pass replaces every draft word. Only run the preceding tail pass for a
        // listener, or when joining a finished sentence can still use its word boundaries.
        if isFinal, wantsDraft || !self.finished.isEmpty, self.start > self.unfinished,
           samples.count - self.heard > (endsRecording ? 0 : Self.pause),
           self.costPerSecond * Double(samples.count - self.unfinished) / Self.sampleRate > 2 * Self.quickPass {
            let last = try await self.pass(over: samples, now: now, with: transcribe)
            if self.staysWhole { return last }
            if wantsDraft { try await draft(last) }
        } else if isFinal, endsRecording, wantsDraft, self.isDrafted, self.heard == samples.count {
            // The last draft already heard everything. Its words are complete, but not definitive.
            let words = self.finished + self.known
            try await draft((.init(text: Self.text(of: words)), words))
        }
        let finishes = !isFinal && self.finishesSentence(policy)
        if isFinal || finishes { self.start = self.unfinished }
        let pass = try await self.pass(over: samples, now: now, with: transcribe)
        if !finishes { self.usualPass = self.lastPassSeconds }
        if policy.hearsOnlyTheEnd, !self.staysWhole, self.lastPassSeconds > Self.quickPass {
            if !self.isDrafted { self.finishSentences(in: samples, after: policy.heardAfter) }
            self.start = max(self.start, Self.quietPlace(in: samples, before: samples.count, by: Self.overlap))
        }
        return pass
    }

    private mutating func pass(
        over samples: [Float], now: () -> TimeInterval, with transcribe: ([Float]) async throws -> Pass
    ) async throws -> Pass {
        self.isDrafted = self.start > self.unfinished
        self.heardFrom = self.isDrafted ? self.start
            : Self.quietPlace(in: samples, before: self.unfinished, by: Self.heardBefore)
        let began = now()
        let pass = try await transcribe(self.heardFrom == 0 ? samples : Array(samples[self.heardFrom...]))
        self.lastPassSeconds = max(0, now() - began)
        self.costPerSecond = self.lastPassSeconds * Self.sampleRate / Double(max(16_000, samples.count - self.heardFrom))
        self.heard = samples.count
        // Only words that spell the text can be joined.
        let isSpelled = Self.text(of: pass.words) == pass.result.text
        guard self.heardFrom > 0 else {
            if !isSpelled { self.staysWhole = true }
            (self.finished, self.known, self.unfinished, self.start) = ([], pass.words, 0, 0)
            return pass
        }
        let from = Double(self.heardFrom) / Self.sampleRate
        let new = pass.words.map { word in
            ASRWordTiming(text: word.text, start: word.start + from, end: word.end + from,
                          timingProvenance: word.timingProvenance?.scoped(to: "from:\(from)"))
        }
        let next = self.isDrafted ? 0 : self.firstUnfinishedWord(in: new)
        guard isSpelled, self.isDrafted || next < new.count else {
            // The recognizer gave no times for these words, or it heard nothing after the finished
            // sentences, where words are known. Such a part cannot be saved, so this phrase is
            // recognized as a whole from now on.
            self.staysWhole = true
            (self.unfinished, self.start) = (0, 0)
            return try await self.pass(over: samples, now: now, with: transcribe)
        }
        if self.isDrafted {
            let (left, right) = Self.seam(self.known, new, from: from)
            self.known = Array(self.known[..<left] + new[right...])
        } else {
            self.known = Array(new[next...])
        }
        let words = self.finished + self.known
        return (.init(text: Self.text(of: words), confidence: pass.result.confidence), words)
    }

    // MARK: Finished sentences

    /// The last word of the sentences that are long enough and have enough speech after them.
    private func lastFinishedWord(heard: Int, after: TimeInterval) -> Int? {
        let from = Double(self.unfinished) / Self.sampleRate, until = Double(heard) / Self.sampleRate
        return self.known.indices.dropLast().last { index in
            let word = self.known[index]
            return word.text.last.map(".!?…".contains) == true
                && word.end - from >= Self.finishedLength && until - word.end >= after
        }
    }

    private mutating func finishSentences(in samples: [Float], after: TimeInterval) {
        guard let last = self.lastFinishedWord(heard: samples.count, after: after) else { return }
        let end = Int(self.known[last].end * Self.sampleRate), next = Int(self.known[last + 1].start * Self.sampleRate)
        self.finished += self.known[...last]
        self.known.removeSubrange(...last)
        self.unfinished = Self.quietest(of: samples, from: end, to: max(end, next))
        self.start = self.unfinished
    }

    /// Where the words after the finished sentences begin. Between two passes a word may move
    /// across the quiet place, so the words on both sides of it decide before their times do.
    private func firstUnfinishedWord(in new: [ASRWordTiming]) -> Int {
        func index(of word: ASRWordTiming?) -> Int? {
            guard let word else { return nil }
            return new.indices.filter { Self.isSame(word, new[$0]) }
                .min { abs(new[$0].start - word.start) < abs(new[$1].start - word.start) }
        }
        if let last = index(of: self.finished.last) { return last + 1 }
        let from = Double(self.unfinished) / Self.sampleRate
        return index(of: self.known.first) ?? new.firstIndex { ($0.start + $0.end) / 2 >= from } ?? new.count
    }

    // MARK: Quiet places

    /// The quietest place that lies `back` seconds before `end`. Zero when that is not speech of this phrase.
    private static func quietPlace(in samples: [Float], before end: Int, by back: ClosedRange<TimeInterval>) -> Int {
        let first = end - Int(back.upperBound * self.sampleRate)
        guard first > 0 else { return 0 }
        return self.quietest(of: samples, from: first, to: end - Int(back.lowerBound * self.sampleRate))
    }

    /// The middle of the quietest 80 ms between two places, or of a shorter gap.
    private static func quietest(of samples: [Float], from first: Int, to last: Int) -> Int {
        let hop = 160, span = 8
        let energy = stride(from: first, through: last - hop, by: hop).map { at in
            samples[at..<at + hop].reduce(Float(0)) { $0 + $1 * $1 }
        }
        guard energy.count > span else { return (first + last) / 2 }
        let sums = (0...energy.count - span).map { at in energy[at..<at + span].reduce(0, +) }
        guard let quietest = sums.indices.min(by: { sums[$0] < sums[$1] }) else { return first }
        return first + (quietest + span / 2) * hop
    }

    // MARK: Drafts

    /// How many known words stay, and the first new word after them.
    private static func seam(_ old: [ASRWordTiming], _ new: [ASRWordTiming], from start: TimeInterval) -> (Int, Int) {
        let end = old.last?.end ?? start
        let middle = (start + end) / 2
        func same(_ i: Int, _ j: Int) -> Bool {
            old.indices.contains(i) && new.indices.contains(j) && self.isSame(old[i], new[j])
        }
        // Equal marks and capitals on both sides of the seam keep the sentence in order.
        func identical(_ i: Int, _ j: Int) -> Double { same(i, j) && old[i].text == new[j].text ? 1 : 0 }
        var best: (left: Int, right: Int, score: Double)?
        for i in old.indices where old[i].end > start {
            for j in new.indices.dropFirst(old[i].start - start < 0.5 ? 1 : 0) where same(i, j) {
                let neighbours = [same(i - 1, j - 1), same(i + 1, j + 1)].count { $0 }
                // Of equal words in a row ("да да да") those at the same time belong together.
                let score = Double(neighbours) + identical(i - 1, j - 1) + identical(i, j)
                    - abs((old[i].start + old[i].end) / 2 - middle) / max(1, end - start)
                    - abs(old[i].start - new[j].start)
                if best.map({ score > $0.score }) ?? true { best = (i, j, score) }
            }
        }
        // The word itself comes from the new text: it has more speech after it.
        if let best { return (best.left, best.right) }
        // No common word: the quiet place separates the two texts.
        guard !new.isEmpty else { return (old.count, 0) }
        return (old.firstIndex { ($0.start + $0.end) / 2 >= start } ?? old.count, 0)
    }

    private static func text(of words: [ASRWordTiming]) -> String {
        words.map(\.text).joined(separator: " ")
    }

    private static func isSame(_ one: ASRWordTiming, _ other: ASRWordTiming) -> Bool {
        abs(one.start - other.start) <= self.drift && self.letters(one.text) == self.letters(other.text)
    }

    private static func letters(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
