@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: a saved correction example is one pair of a recording and its description. Finding the folder is not enough:
/// a damaged, incomplete or foreign pair is refused and never overwritten.
final class PichiDictionaryArchiveDamageTests: XCTestCase {
    func testDamagedIncompleteAndForeignPairsAreRefusedAndKept() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("correction-archive-damage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let samples: [Float] = (0..<16_000).map { sin(Float($0) * 0.01) * 0.25 }
        let recording = try XCTUnwrap(
            DictionaryCorrectionRecording(model: "fixture", rawTranscript: "Send Nora the report.", samples: samples, now: Date())
        )
        let example = DictionaryCorrectionExample(
            id: UUID(),
            recording: recording,
            originalText: "Send Nora the report.",
            correctedText: "Send Norah the report.",
            heardWord: "Nora",
            correctedWord: "Norah"
        )
        try await DictionaryCorrectionArchive(directory: root).saveAccepted(example)
        let folder = root.appendingPathComponent(example.id.uuidString)
        let json = try Data(contentsOf: folder.appendingPathComponent("example.json"))
        let reopened = DictionaryCorrectionArchive(directory: root)
        try await reopened.saveAccepted(example)

        // Existing presence is not idempotent success if either member is damaged or foreign.
        let audioURL = folder.appendingPathComponent("audio.wav")
        let originalAudio = try Data(contentsOf: audioURL)
        try Data([0, 1]).write(to: audioURL)
        do {
            try await reopened.saveAccepted(example)
            XCTFail("Damaged PCM must fail")
        } catch {}
        let damagedAudio = try Data(contentsOf: audioURL)
        XCTAssertTrue(damagedAudio == Data([0, 1]), "Never overwrite damaged evidence")
        try originalAudio.write(to: audioURL)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("example.json"))
        do {
            try await reopened.saveAccepted(example)
            XCTFail("Incomplete pair must fail")
        } catch {}
        let retainedAudio = try Data(contentsOf: audioURL)
        XCTAssertTrue(retainedAudio == originalAudio)
        try json.write(to: folder.appendingPathComponent("example.json"))
        let foreign = DictionaryCorrectionExample(
            id: example.id,
            recording: recording,
            originalText: example.originalText,
            correctedText: "foreign",
            heardWord: "Nora",
            correctedWord: "Foreign"
        )
        do {
            try await reopened.saveAccepted(foreign)
            XCTFail("Foreign metadata must fail")
        } catch {}
        let retainedJSON = try Data(contentsOf: folder.appendingPathComponent("example.json"))
        XCTAssertTrue(retainedJSON == json)
        try await reopened.saveAccepted(example)
    }
}
