@testable import FluidVoice_Debug
import XCTest

/// A dictionary saved by the Mac app opens on a phone as it is.
@MainActor
final class MacDictionaryExportTests: XCTestCase {
    func testTheExportedFileOpensAsADictionary() throws {
        let document = DictionaryTransferDocument(replacements: [.init(from: ["клод", "клауд"], to: "Claude")], customWords: ["Pichi", "GigaAM"])
        let file = try WordDictionaryFile(data: DictionaryTransferService.shared.encode(document))
        XCTAssertEqual(file.words.map(\.text), ["Claude", "Pichi", "GigaAM"])
        XCTAssertEqual(file.words.map(\.heardAs), [["клод", "клауд"], [], []])
    }
}
