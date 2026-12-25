import Foundation

/// Exact inference input and word position before overlap ownership removes context words.
/// The range is in samples from the runtime call's input, not a measured speech envelope.
public struct GigaAMWordSourceContext: Sendable, Equatable {
    public let sampleRange: Range<Int>
    public let wordIndex: Int

    public init(sampleRange: Range<Int>, wordIndex: Int) {
        self.sampleRange = sampleRange
        self.wordIndex = wordIndex
    }

    public var isValid: Bool {
        self.sampleRange.lowerBound >= 0 && !self.sampleRange.isEmpty
            && (0..<8_192).contains(self.wordIndex)
    }
}

public struct GigaAMWordTiming: Sendable, Equatable {
    public let text: String
    public let start: TimeInterval
    public let end: TimeInterval
    public let confidence: Float
    public let sourceContext: GigaAMWordSourceContext?

    public init(text: String, start: TimeInterval, end: TimeInterval, confidence: Float,
                sourceContext: GigaAMWordSourceContext? = nil) {
        self.text = text
        self.start = start
        self.end = end
        self.confidence = confidence
        self.sourceContext = sourceContext
    }
}

public struct GigaAMTranscript: Sendable {
    public let text: String
    public let confidence: Float
    /// Approximate lexical CTC emission spans at 40 ms resolution, not forced alignment.
    /// Separate punctuation emissions do not extend a word containing letters or digits.
    public let words: [GigaAMWordTiming]
    public let endOfUtteranceProbability: Float?
    public let processingDuration: TimeInterval
    public let encoderWindows: [GigaAMEncoderWindow]
    /// Work performed for this exact call, captured before another actor job
    /// can replace the runtime's diagnostic lastTranscriptionWork property.
    public let inferenceWork: GigaAMTranscriptionWork?

    public init(text: String, confidence: Float, words: [GigaAMWordTiming], endOfUtteranceProbability: Float?, processingDuration: TimeInterval,
                encoderWindows: [GigaAMEncoderWindow] = [], inferenceWork: GigaAMTranscriptionWork? = nil) {
        self.text = text
        self.confidence = confidence
        self.words = words
        self.endOfUtteranceProbability = endOfUtteranceProbability
        self.processingDuration = processingDuration
        self.encoderWindows = encoderWindows
        self.inferenceWork = inferenceWork
    }
}

struct GigaAMVocabulary: Sendable {
    let tokens: [String]
    let blankID: Int
    let unknownID: Int?
    let subword: Bool

    static let russianCharacters = GigaAMVocabulary(
        tokens: [" "] + (0..<32).map { String(UnicodeScalar(0x0430 + $0)!) } + ["<blk>"],
        blankID: 33,
        unknownID: nil,
        subword: false
    )

    init(tokens: [String], blankID: Int, unknownID: Int?, subword: Bool) {
        self.tokens = tokens
        self.blankID = blankID
        self.unknownID = unknownID
        self.subword = subword
    }

    init(contents: String) throws {
        var entries: [Int: String] = [:]
        for line in contents.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let separator = line.lastIndex(of: " "),
                  let id = Int(line[line.index(after: separator)...]),
                  id >= 0, id < 65_536, entries[id] == nil else {
                throw GigaAMError.invalidVocabulary
            }
            entries[id] = String(line[..<separator])
        }
        guard !entries.isEmpty,
              let maximum = entries.keys.max(), entries.count == maximum + 1 else {
            throw GigaAMError.invalidVocabulary
        }
        let tokens = (0...maximum).map { entries[$0]! }
        guard let blank = tokens.firstIndex(of: "<blk>") else { throw GigaAMError.invalidVocabulary }
        self.init(tokens: tokens, blankID: blank, unknownID: tokens.firstIndex(of: "<unk>"), subword: tokens.contains { $0.contains("▁") })
    }
}

/// Already-collapsed native CTC evidence, independent of its inference backend.
struct GigaAMCTCEmission: Sendable {
    let piece: String
    let start: TimeInterval
    let end: TimeInterval
    let confidence: Float

    init(piece: String, start: TimeInterval, end: TimeInterval, confidence: Float) {
        self.piece = piece
        self.start = start
        self.end = end
        // Some runtimes do not provide calibrated token probabilities. Preserve
        // their text while using finite zero for the existing unknown-score slot.
        self.confidence = confidence.isFinite && (0...1).contains(confidence) ? confidence : 0
    }
}

struct GigaAMCTC {
    static let frameDuration: TimeInterval = 0.04

    /// One greedy CTC token and the frames of its run, before words are assembled.
    struct Token {
        let id: Int
        let startFrame: Int
        var endFrame: Int
        var probability: Float
    }

    static func decode(logProbabilities: [Float], frameCount: Int, vocabulary: GigaAMVocabulary, audioDuration: TimeInterval) throws -> [GigaAMWordTiming] {
        guard frameCount >= 0, logProbabilities.count == frameCount * vocabulary.tokens.count else {
            throw GigaAMError.invalidOutput
        }
        let collapsed = Self.collapse(logProbabilities: logProbabilities, frameCount: frameCount, vocabulary: vocabulary)
        let emissions = Self.restoringLostBoundaries(collapsed, logProbabilities: logProbabilities, vocabulary: vocabulary).map {
            GigaAMCTCEmission(
                piece: vocabulary.tokens[$0.id],
                start: Double($0.startFrame) * Self.frameDuration,
                end: Double($0.endFrame + 1) * Self.frameDuration,
                confidence: $0.probability
            )
        }
        return try Self.words(emissions: emissions, subword: vocabulary.subword, audioDuration: audioDuration)
    }

    /// The greedy CTC tokens: the best class of every frame, with its runs
    /// merged and blanks and unknown pieces dropped.
    private static func collapse(logProbabilities: [Float], frameCount: Int, vocabulary: GigaAMVocabulary) -> [Token] {
        let width = vocabulary.tokens.count
        var tokens: [Token] = []
        var previous = -1
        for frame in 0..<frameCount {
            let offset = frame * width
            var best = 0
            for index in 1..<width where logProbabilities[offset + index] > logProbabilities[offset + best] {
                best = index
            }
            let probability = min(1, max(0, exp(logProbabilities[offset + best])))
            if best != vocabulary.blankID && best != vocabulary.unknownID {
                if best != previous {
                    tokens.append(Token(id: best, startFrame: frame, endFrame: frame, probability: probability))
                } else if !tokens.isEmpty {
                    tokens[tokens.count - 1].endFrame = frame
                    tokens[tokens.count - 1].probability = max(tokens[tokens.count - 1].probability, probability)
                }
            }
            previous = best
        }
        return tokens
    }

    /// A token of a runtime that collapses the frames itself: its number, its
    /// first frame and the emission it reports.
    struct EngineToken {
        let id: Int
        let startFrame: Int
        let emission: GigaAMCTCEmission
    }

    /// The same rule for a runtime that returns collapsed tokens together with
    /// the scores of every frame. Its tokens keep their own emissions, and all of
    /// them stay as they are when the scores do not spell exactly these tokens.
    static func restoringLostBoundaries(
        in engine: [EngineToken],
        logProbabilities: [Float],
        vocabulary: GigaAMVocabulary
    ) -> [GigaAMCTCEmission] {
        let width = vocabulary.tokens.count
        let unchanged = engine.map(\.emission)
        guard width > 0, logProbabilities.count % width == 0 else { return unchanged }
        let collapsed = Self.collapse(
            logProbabilities: logProbabilities,
            frameCount: logProbabilities.count / width,
            vocabulary: vocabulary
        )
        guard collapsed.count == engine.count,
              zip(collapsed, engine).allSatisfy({ $0.id == $1.id && $0.startFrame == $1.startFrame })
        else { return unchanged }
        let own = Dictionary(uniqueKeysWithValues: engine.map { ($0.startFrame, $0) })
        return Self.restoringLostBoundaries(collapsed, logProbabilities: logProbabilities, vocabulary: vocabulary).map {
            if let token = own[$0.startFrame], token.id == $0.id { return token.emission }
            // A restored piece has no probability that the runtime reported. Its times are
            // counted in milliseconds as the runtime counts its own: 35 * 0.04 is a little
            // more than 1400 / 1000, so a piece restored into its word's frame would start
            // after the word and `words` would refuse the whole window.
            return GigaAMCTCEmission(
                piece: vocabulary.tokens[$0.id],
                start: Double($0.startFrame * 40) / 1_000,
                end: Double(($0.endFrame + 1) * 40) / 1_000,
                confidence: 0
            )
        }
    }

    private static let boundaryMarks: Set<String> = [".", ",", "?", "!", ":", ";"]

    /// Greedy decoding can drop the first piece of the word after a punctuation mark: its
    /// probability is spread over a few frames in each of which blank narrowly wins, so the
    /// next piece glues to the mark ("года.ринимает"). Where a letter piece without a word
    /// boundary follows a mark, the CTC alignments of the frames between the two are summed,
    /// and if a boundary there is more likely than none, the likeliest one is restored.
    /// Digits are never touched ("3,5"), and a confident dot inside an abbreviation or an
    /// address stays ("т.е.", "pichi.ai"). Takes the log probabilities of every frame, so any
    /// backend that returns them shares this one rule.
    static func restoringLostBoundaries(
        _ tokens: [Token],
        logProbabilities: [Float],
        vocabulary: GigaAMVocabulary
    ) -> [Token] {
        guard vocabulary.subword else { return tokens }
        var restored: [Token] = []
        restored.reserveCapacity(tokens.count)
        for word in tokens {
            guard let mark = restored.last,
                  Self.boundaryMarks.contains(vocabulary.tokens[mark.id]),
                  vocabulary.tokens[word.id].first?.isLetter == true,
                  let boundary = Self.lostBoundary(
                      between: mark,
                      and: word,
                      logProbabilities: logProbabilities,
                      vocabulary: vocabulary
                  )
            else {
                restored.append(word)
                continue
            }
            restored.append(boundary.token)
            if !boundary.replacesWord { restored.append(word) }
        }
        return restored
    }

    /// The likeliest boundary between `mark` and `word`: either a lost piece ("▁" or "▁П")
    /// before the word, or the word itself in its spaced form ("▁при" heard as "ри"). Nil
    /// when all of those together are less likely than the two pieces with no boundary.
    private static func lostBoundary(
        between mark: Token,
        and word: Token,
        logProbabilities: [Float],
        vocabulary: GigaAMVocabulary
    ) -> (token: Token, replacesWord: Bool)? {
        let width = vocabulary.tokens.count
        let frames = mark.startFrame...word.endFrame
        // Every frame is scaled by its best class, which scales all label sequences alike.
        let peaks = frames.map { logProbabilities[($0 * width)..<(($0 + 1) * width)].max() ?? 0 }
        func alignment(_ labels: [Int]) -> Double {
            Self.alignmentProbability(of: labels, frames: frames, blank: vocabulary.blankID) { frame, id in
                Double(exp(logProbabilities[frame * width + id] - peaks[frame - frames.lowerBound]))
            }
        }
        let body = vocabulary.tokens[word.id].lowercased()
        let joined = alignment([mark.id, word.id])
        var separated = 0.0
        var best: (id: Int, replacesWord: Bool, probability: Double)?
        func consider(_ id: Int, replacesWord: Bool) {
            let probability = alignment(replacesWord ? [mark.id, id] : [mark.id, id, word.id])
            separated += probability
            if probability > (best?.probability ?? 0) { best = (id, replacesWord, probability) }
        }
        for (id, piece) in vocabulary.tokens.enumerated() where piece.hasPrefix("▁") {
            let spaced = piece.dropFirst().lowercased()
            if spaced.count <= 1 { consider(id, replacesWord: false) }
            if spaced.hasSuffix(body), spaced.count - body.count <= 1 { consider(id, replacesWord: true) }
        }
        guard let best, separated > joined else { return nil }
        // A lost piece takes the frame between the two where it was likeliest.
        let candidates = best.replacesWord ? word.startFrame...word.endFrame
            : min(mark.endFrame + 1, word.startFrame)...word.startFrame
        let frame = candidates.max { logProbabilities[$0 * width + best.id] < logProbabilities[$1 * width + best.id] }
            ?? word.startFrame
        let probability = min(1, max(0, exp(logProbabilities[frame * width + best.id])))
        let token = best.replacesWord
            ? Token(id: best.id, startFrame: word.startFrame, endFrame: word.endFrame, probability: probability)
            : Token(id: best.id, startFrame: frame, endFrame: frame, probability: probability)
        return (token, best.replacesWord)
    }

    /// CTC forward probability that `frames` spell exactly `labels`.
    private static func alignmentProbability(
        of labels: [Int],
        frames: ClosedRange<Int>,
        blank: Int,
        probability: (Int, Int) -> Double
    ) -> Double {
        // States alternate blank and label: blank, labels[0], blank, ..., labels[n - 1], blank.
        let count = labels.count * 2 + 1
        var alpha = [Double](repeating: 0, count: count)
        alpha[0] = probability(frames.lowerBound, blank)
        alpha[1] = probability(frames.lowerBound, labels[0])
        for frame in frames.dropFirst() {
            var next = [Double](repeating: 0, count: count)
            for state in 0..<count {
                var sum = alpha[state]
                if state >= 1 { sum += alpha[state - 1] }
                // Two different labels need no blank between them.
                if state >= 3, state % 2 == 1, labels[state / 2] != labels[state / 2 - 1] { sum += alpha[state - 2] }
                next[state] = sum * probability(frame, state % 2 == 0 ? blank : labels[state / 2])
            }
            alpha = next
        }
        return alpha[count - 1] + alpha[count - 2]
    }

    /// Both ONNX logits and native GGUF tokens use the same lexical envelope.
    static func words(emissions: [GigaAMCTCEmission], subword: Bool,
                      audioDuration: TimeInterval) throws -> [GigaAMWordTiming] {
        guard audioDuration.isFinite, audioDuration >= 0,
              emissions.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end >= $0.start }),
              zip(emissions, emissions.dropFirst()).allSatisfy({ $0.start <= $1.start }) else {
            throw GigaAMError.invalidOutput
        }
        var words: [GigaAMWordTiming] = []
        var currentText = ""
        var start = 0.0
        var end = 0.0
        var probabilities: [Float] = []
        var lexicalStart: TimeInterval?
        var lexicalEnd: TimeInterval?
        func flush() {
            guard !currentText.isEmpty else { return }
            // A punctuation token can be emitted much later than the spoken word, or
            // remain selected through a pause. Preserve its text and confidence, but
            // do not use that separate emission as acoustic evidence for the word.
            // Punctuation-only units retain their original complete emission span.
            let wordStart = lexicalStart ?? start
            let wordEnd = lexicalEnd ?? end
            words.append(GigaAMWordTiming(text: currentText, start: min(wordStart, audioDuration), end: min(max(wordStart + Self.frameDuration, wordEnd), audioDuration), confidence: probabilities.reduce(0, +) / Float(max(1, probabilities.count))))
            currentText = ""
            probabilities = []
            lexicalStart = nil
            lexicalEnd = nil
        }
        for token in emissions {
            let wordBoundary = subword ? token.piece.hasPrefix("▁") : token.piece == " "
            if wordBoundary { flush() }
            let piece = subword ? token.piece.replacingOccurrences(of: "▁", with: " ") : token.piece
            let body = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            if currentText.isEmpty { start = token.start }
            currentText += body
            end = token.end
            if body.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
                if lexicalStart == nil { lexicalStart = token.start }
                lexicalEnd = end
            }
            probabilities.append(token.confidence)
        }
        flush()
        return words
    }
}

public enum GigaAMError: LocalizedError {
    case frontendInitialization
    case invalidVocabulary
    case invalidOutput
    case invalidAudio
    case missingModels(URL)
    case checksumMismatch(String)
    case notPrepared
    case incompatibleModel
    case memoryBudgetExceeded

    public var errorDescription: String? {
        switch self {
        case .frontendInitialization: return "GigaAM audio frontend could not initialize."
        case .invalidVocabulary: return "GigaAM vocabulary is invalid or incomplete."
        case .invalidOutput: return "GigaAM returned an incompatible tensor."
        case .invalidAudio: return "GigaAM expects finite 16 kHz mono PCM samples."
        case .missingModels(let directory): return "Import the GigaAM model folder in Settings. Expected model files in \(directory.path)."
        case .checksumMismatch(let file): return "GigaAM checksum verification failed for \(file)."
        case .notPrepared: return "GigaAM is not loaded."
        case .incompatibleModel: return "This export is not a supported GigaAM v3 CTC model."
        case .memoryBudgetExceeded: return "Not enough memory is available for this GigaAM export. Close other apps and try again."
        }
    }
}
