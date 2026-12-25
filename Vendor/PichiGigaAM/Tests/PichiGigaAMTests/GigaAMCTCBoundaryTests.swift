import Foundation
import XCTest
#if canImport(PichiGigaAM)
@testable import PichiGigaAM
#endif

/// The word boundary that greedy CTC decoding can lose right after a punctuation mark.
/// Synthetic probabilities only, shaped like the ones measured on synthetic speech.
final class GigaAMCTCBoundaryTests: XCTestCase {
    private static let pieces = [
        "▁", ".", ",", "?", "-", "▁П", "▁при", "▁про", "ри", "шли", "▁Павел", "▁да", "он",
        "▁из", "за", "▁3", "5", "▁т", "е", "▁mail", "r", "u", "<blk>",
    ]

    /// Every frame names the likely pieces; all others are practically impossible.
    private func words(_ frames: [[String: Float]]) throws -> [GigaAMWordTiming] {
        let pieces = Self.pieces
        let vocabulary = GigaAMVocabulary(tokens: pieces, blankID: pieces.count - 1, unknownID: nil, subword: true)
        let logProbabilities = frames.flatMap { frame in pieces.map { log(frame[$0] ?? 1e-9) } }
        return try GigaAMCTC.decode(
            logProbabilities: logProbabilities,
            frameCount: frames.count,
            vocabulary: vocabulary,
            audioDuration: Double(frames.count) * GigaAMCTC.frameDuration
        )
    }

    private let blank: [String: Float] = ["<blk>": 1]

    func testRestoresTheLetterPieceThatBlankNarrowlyBeatInEveryFrame() throws {
        let words = try self.words([
            ["▁Павел": 1], [".": 0.72, "▁": 0.2], self.blank, self.blank,
            ["<blk>": 0.605, "▁П": 0.394], ["<blk>": 0.531, "▁П": 0.468],
            ["ри": 0.545, "▁при": 0.455], ["шли": 1],
        ])
        XCTAssertEqual(words.map(\.text), ["Павел.", "Пришли"])
        // The restored piece starts at its likeliest frame, not at the next piece.
        XCTAssertEqual(words[1].start, 0.20, accuracy: 0.000_001)
        XCTAssertEqual(words[1].end, 0.32, accuracy: 0.000_001)
        XCTAssertEqual(words[1].confidence, (0.468 + 0.545 + 1) / 3, accuracy: 0.0001)
    }

    func testReplacesThePieceWithItsSpacedFormWhenThatIsLikelier() throws {
        let words = try self.words([
            ["▁Павел": 1], [".": 1], ["<blk>": 0.7, "▁П": 0.3], ["ри": 0.52, "▁при": 0.48], ["шли": 1],
        ])
        XCTAssertEqual(words.map(\.text), ["Павел.", "пришли"])
        XCTAssertEqual(words[1].start, 0.12, accuracy: 0.000_001)
        XCTAssertEqual(words[1].confidence, (0.48 + 1) / 2, accuracy: 0.0001)
    }

    func testRestoresABareSpaceWhenOnlyTheSpaceWasLost() throws {
        let words = try self.words([
            ["▁да": 1], [",": 1], ["<blk>": 0.55, "▁": 0.45], ["<blk>": 0.55, "▁": 0.45], ["он": 1],
        ])
        XCTAssertEqual(words.map(\.text), ["да,", "он"])
        XCTAssertEqual(words[1].start, 0.16, accuracy: 0.000_001)
    }

    func testNeverSplitsNumbers() throws {
        let words = try self.words([
            ["▁3": 1], [",": 1], ["<blk>": 0.55, "▁": 0.45], ["<blk>": 0.55, "▁": 0.45], ["5": 1],
        ])
        XCTAssertEqual(words.map(\.text), ["3,5"])
    }

    func testKeepsDotsInsideAddressesAndAbbreviations() throws {
        let address = try self.words([
            ["▁mail": 1], [".": 1], ["<blk>": 0.9, "▁": 0.1], ["r": 1], ["u": 1],
        ])
        XCTAssertEqual(address.map(\.text), ["mail.ru"])
        let abbreviation = try self.words([
            ["▁т": 1], [".": 1], ["<blk>": 0.8, "▁": 0.2], ["е": 1], [".": 1],
        ])
        XCTAssertEqual(abbreviation.map(\.text), ["т.е."])
    }

    func testLeavesHyphensAndSpacedTextAlone() throws {
        // A hyphen joins words, so even a likely boundary after it is not restored.
        let hyphenated = try self.words([
            ["▁из": 1], ["-": 1], ["<blk>": 0.55, "▁": 0.45], ["<blk>": 0.55, "▁": 0.45], ["за": 1],
        ])
        XCTAssertEqual(hyphenated.map(\.text), ["из-за"])
        let spaced = try self.words([
            ["▁да": 1], [",": 1], self.blank, ["▁Павел": 1], ["?": 1],
        ])
        XCTAssertEqual(spaced.map(\.text), ["да,", "Павел?"])
        XCTAssertEqual(spaced[1].start, 0.12, accuracy: 0.000_001)
        XCTAssertEqual(spaced[1].confidence, 1, accuracy: 0.000_001)
    }

    /// The iPhone and iPad engine collapses the frames itself and hands out
    /// their scores.
    private func engineEmissions(_ frames: [[String: Float]], tokens: [(String, Int)],
                                 dropping: Int = 0) -> [GigaAMCTCEmission] {
        let pieces = Self.pieces
        let vocabulary = GigaAMVocabulary(tokens: pieces, blankID: pieces.count - 1, unknownID: nil, subword: true)
        var logProbabilities = frames.flatMap { frame in pieces.map { log(frame[$0] ?? 1e-9) } }
        logProbabilities.removeLast(dropping)
        let engine = tokens.map { piece, frame in
            GigaAMCTC.EngineToken(id: pieces.firstIndex(of: piece)!, startFrame: frame,
                                  emission: .init(piece: piece, start: Double(frame * 40) / 1_000,
                                                  end: Double(frame * 40 + 40) / 1_000, confidence: 0))
        }
        return GigaAMCTC.restoringLostBoundaries(in: engine, logProbabilities: logProbabilities,
                                                 vocabulary: vocabulary)
    }

    func testTheEnginePathRestoresTheSamePieceAndKeepsItsOwnTokens() throws {
        let emissions = self.engineEmissions([
            ["▁Павел": 1], [".": 0.72, "▁": 0.2], self.blank, self.blank,
            ["<blk>": 0.605, "▁П": 0.394], ["<blk>": 0.531, "▁П": 0.468],
            ["ри": 0.545, "▁при": 0.455], ["шли": 1],
        ], tokens: [("▁Павел", 0), (".", 1), ("ри", 6), ("шли", 7)])
        XCTAssertEqual(emissions.map(\.piece), ["▁Павел", ".", "▁П", "ри", "шли"])
        XCTAssertEqual(emissions[2].start, 0.20, accuracy: 0.000_001)
        XCTAssertEqual(emissions[2].end, 0.24, accuracy: 0.000_001)
        XCTAssertEqual(emissions[2].confidence, 0)
        XCTAssertEqual(emissions[3].start, 0.24, accuracy: 0.000_001)
        let words = try GigaAMCTC.words(emissions: emissions, subword: true, audioDuration: 0.32)
        XCTAssertEqual(words.map(\.text), ["Павел.", "Пришли"])
    }

    func testTheEnginePathReplacesAGluedPieceInItsOwnFrame() {
        let emissions = self.engineEmissions(
            [["▁Павел": 1], [".": 1], ["<blk>": 0.7, "▁П": 0.3], ["ри": 0.52, "▁при": 0.48], ["шли": 1]],
            tokens: [("▁Павел", 0), (".", 1), ("ри", 3), ("шли", 4)]
        )
        XCTAssertEqual(emissions.map(\.piece), ["▁Павел", ".", "▁при", "шли"])
        XCTAssertEqual(emissions[2].start, 0.12, accuracy: 0.000_001)
        XCTAssertEqual(emissions[2].end, 0.16, accuracy: 0.000_001)
    }

    /// The engine counts milliseconds: frame 35 starts at 1400 / 1000, while 35 * 0.04
    /// is a little more. A piece restored into the word's own frame must not start after it.
    func testAPieceRestoredIntoTheWordsOwnFrameKeepsTheOrder() throws {
        let emissions = self.engineEmissions(
            Array(repeating: self.blank, count: 31) + [
                ["▁да": 1], [".": 1], ["<blk>": 0.55, "▁П": 0.45], ["<blk>": 0.55, "▁П": 0.45],
                ["ри": 0.5, "▁П": 0.48],
            ],
            tokens: [("▁да", 31), (".", 32), ("ри", 35)]
        )
        XCTAssertEqual(emissions.map(\.piece), ["▁да", ".", "▁П", "ри"])
        let words = try GigaAMCTC.words(emissions: emissions, subword: true, audioDuration: 1.44)
        XCTAssertEqual(words.map(\.text), ["да.", "При"])
    }

    func testEngineTokensThatTheScoresDoNotSpellStayAsTheyAre() {
        let frames: [[String: Float]] = [
            ["▁Павел": 1], [".": 1], ["<blk>": 0.55, "▁П": 0.45], ["<blk>": 0.55, "▁П": 0.45], ["ри": 1],
        ]
        func pieces(_ riFrame: Int, dropping: Int = 0) -> [String] {
            self.engineEmissions(frames, tokens: [("▁Павел", 0), (".", 1), ("ри", riFrame)], dropping: dropping).map(\.piece)
        }
        XCTAssertEqual(pieces(4), ["▁Павел", ".", "▁П", "ри"])
        // An engine that decodes differently, or scores of another shape, keeps its text.
        XCTAssertEqual(pieces(3), ["▁Павел", ".", "ри"])
        XCTAssertEqual(pieces(4, dropping: 3), ["▁Павел", ".", "ри"])
    }
}
