import FluidAudio
@testable import FluidVoice_Debug
import XCTest

final class ParakeetBoundaryTests: XCTestCase {
    func testASeparatorNeverTakesTheStartTimeOfTheNextWord() throws {
        for tokens in [["▁Москва", "<unk>", "Берлин"], ["▁Москва", "▁", "<unk>", "Берлин"]] {
            let result = ASRResult(
                text: tokens.joined().replacingOccurrences(of: "▁", with: " ").trimmingCharacters(in: .whitespaces),
                confidence: 0.9,
                duration: 3,
                processingTime: 0.1,
                tokenTimings: tokens.enumerated().map { index, token in
                    TokenTiming(token: token, tokenId: index, startTime: Double(index) * 0.4, endTime: Double(index + 1) * 0.4, confidence: 0.9)
                }
            )
            let read = FluidAudioProvider.readable(result)
            let timings = try XCTUnwrap(read.tokenTimings)
            let acoustic = WordAudioChunkExtractor.words(from: timings)
            let displayed = FluidAudioProvider.makeWordTimings(from: timings)
            XCTAssertEqual(read.text, "Москва Берлин")
            XCTAssertEqual(acoustic.map(\.text), ["Москва", "Берлин"])
            XCTAssertEqual(displayed.map(\.text), acoustic.map(\.text))
            XCTAssertEqual(displayed.map(\.start), acoustic.map(\.startTime))
            XCTAssertEqual(acoustic.last?.startTime, Double(tokens.count - 1) * 0.4)
        }
    }
}
