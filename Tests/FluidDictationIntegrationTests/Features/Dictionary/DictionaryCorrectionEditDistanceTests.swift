@testable import FluidVoice_Debug
import XCTest

final class DictionaryCorrectionEditDistanceTests: XCTestCase {
    private typealias Policy = DictionaryCorrectionEditPolicy

    func testDistanceCountsCharactersWithoutFoldingOrTranspositions() {
        let examples = [
            ("", "", 0), ("", "👩🏽‍💻🇦🇲", 2), ("a\r\nb", "ab", 1),
            ("йёé", "и\u{306}е\u{308}e\u{301}", 0), ("е", "ё", 1),
            ("AС", "ac", 2), ("C++", "C#", 2), ("а\u{0}б", "аб", 1),
            ("x👨‍👩‍👧‍👦y", "x👋🏻y", 1), ("кошка", "крошка", 1),
            ("ab", "ba", 2), ("kitten", "sitting", 3), ("abc", "xyz", 3)
        ]
        for (a, b, distance) in examples {
            self.check(a, b, expected: distance)
            self.check(b, a, expected: distance)
        }
    }

    func testCutoffAtBothEdgesOfTheBandAndBeyondMachineWordLength() {
        let middle = String(repeating: "я👩🏽‍💻", count: 64)
        let a = "prefixXX" + middle + "tail"
        let b = "prefix" + middle + "YYtail"
        self.check(a, b, expected: 4)
        self.check(b, a, expected: 4)
        self.check(middle, String(repeating: "е", count: 128), expected: 128)
        self.check("👋" + middle, "👋" + middle + "字字字", expected: 3)
        XCTAssertEqual(Policy.editDistance("a", "b", limit: .min), 1)
        XCTAssertEqual(Policy.editDistance("a", "a", limit: -1), 0)
    }

    func testShortWordsAgainstFullMatrix() {
        var words = [""]
        for length in 0..<4 {
            words += words.filter { $0.count == length }.flatMap { [$0 + "а", $0 + "b"] }
        }
        for a in words {
            for b in words {
                self.check(a, b, expected: self.reference(Array(a), Array(b)))
            }
        }
    }

    private func check(_ a: String, _ b: String, expected: Int) {
        XCTAssertEqual(Policy.editDistance(a, b), expected, "\(a) / \(b)")
        for limit in [0, 1, 2, 3, 4, max(0, expected - 1), expected, Int.max - 1, Int.max] {
            let capped = expected <= limit ? expected : limit + 1
            XCTAssertEqual(Policy.editDistance(a, b, limit: limit), capped, "\(a) / \(b), limit \(limit)")
        }
    }

    /// Independent full matrix without trimming, row reuse or a cutoff.
    private func reference(_ a: [Character], _ b: [Character]) -> Int {
        var matrix = Array(repeating: Array(0...b.count), count: a.count + 1)
        for i in a.indices {
            matrix[i + 1][0] = i + 1
            for j in b.indices {
                let substitution = matrix[i][j] + (a[i] == b[j] ? 0 : 1)
                matrix[i + 1][j + 1] = min(matrix[i][j + 1] + 1, matrix[i + 1][j] + 1, substitution)
            }
        }
        return matrix[a.count][b.count]
    }
}
