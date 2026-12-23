#if DICTIONARY_TIMING_STANDALONE
import Foundation

struct DictionaryCorrectionExample {}
struct DictionaryLearningAudioEvidence {}
struct DictionaryNegativeCorrection {}

@main struct DictionaryCorrectionTimingTests {
    static func main() {
        let word = NSRange(location: 5, length: 4)
        for delay: UInt64 in [750_000_000, 1_000_000_000, 2_000_000_000, 3_000_000_000] {
            for offset in [5, 7, 9] {
                precondition(DictionaryCorrectionTiming.delay(selection: .init(location: offset, length: 0), candidate: word, inactivity: delay) == delay)
            }
            for offset in [0, 4, 10, 15] {
                precondition(DictionaryCorrectionTiming.delay(selection: .init(location: offset, length: 0), candidate: word, inactivity: delay) == 0)
            }
            precondition(DictionaryCorrectionTiming.delay(selection: nil, candidate: word, inactivity: delay) == delay)
        }
        precondition(DictionaryCorrectionAnchor.range(of: "word", value: "abc word\n", caret: 9) == NSRange(location: 4, length: 4))
        print("PASS: all four inactivity delays, caret edges, missing selection, immediate completion and newline anchoring")
    }
}
#endif
