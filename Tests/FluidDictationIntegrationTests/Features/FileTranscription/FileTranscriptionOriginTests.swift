@testable import FluidVoice_Debug
import Foundation
import XCTest

/// The history shows which files an agent, a script or another program had transcribed.
/// The mark is optional, so what an earlier version saved opens unchanged, and what this one saves opens in an earlier one.
final class FileTranscriptionOriginTests: XCTestCase {
    private func entry(origin: FileTranscriptionOrigin?) -> FileTranscriptionEntry {
        FileTranscriptionEntry(from: TranscriptionResult(
            text: "Привет", confidence: 1, duration: 3, processingTime: 1, fileName: "voice.ogg", origin: origin
        ))
    }

    func testTheOriginSurvivesSavingAndReading() throws {
        for origin in FileTranscriptionOrigin.allCases {
            let data = try JSONEncoder().encode(self.entry(origin: origin))
            let read = try JSONDecoder().decode(FileTranscriptionEntry.self, from: data)
            XCTAssertEqual(read.requestedBy, origin)
            XCTAssertEqual(read.toTranscriptionResult().fileName, "voice.ogg")
        }
    }

    func testAFileTranscribedOnTheFilesPageHasNoMark() throws {
        let data = try JSONEncoder().encode(self.entry(origin: nil))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["origin"], "Nothing new is written for the common case")
        XCTAssertNil(try JSONDecoder().decode(FileTranscriptionEntry.self, from: data).requestedBy)
    }

    func testHistoryWrittenByAnEarlierVersionStillOpens() throws {
        let earlier = """
        {"id":"\(UUID().uuidString)","timestamp":790000000,"fileName":"old.m4a","duration":5,"confidence":1,"processingTime":1,"text":"Старый текст"}
        """
        let entry = try JSONDecoder().decode(FileTranscriptionEntry.self, from: Data(earlier.utf8))
        XCTAssertEqual(entry.fileName, "old.m4a")
        XCTAssertNil(entry.requestedBy)
    }

    func testAMarkFromALaterVersionIsKeptButNotShown() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(self.entry(origin: .agent))) as? [String: Any])
        object["origin"] = "somethingNew"
        let data = try JSONSerialization.data(withJSONObject: object)
        let entry = try JSONDecoder().decode(FileTranscriptionEntry.self, from: data)
        XCTAssertNil(entry.requestedBy, "The app does not guess what it does not know")
        let again = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any]
        XCTAssertEqual(again?["origin"] as? String, "somethingNew", "Saving again does not lose it")
    }

    func testEachOriginHasItsOwnWordAndSymbol() {
        let titles = FileTranscriptionOrigin.allCases.map(\.title)
        XCTAssertEqual(Set(titles).count, titles.count)
        XCTAssertEqual(Set(FileTranscriptionOrigin.allCases.map(\.symbol)).count, titles.count)
    }
}
