import Foundation
import XCTest

@testable import FluidVoice_Debug

/// A recording that ends without the person's Stop: the microphone was lost, or the account is being closed.
final class LostMicrophoneOutputRouteTests: XCTestCase {
    @MainActor
    func testPracticePhraseStaysOnThePracticePageAndOtherWordsAreOnlySaved() {
        let practice = ContentView.DictationOutputRoute.onboardingSandbox.whenEndedWithoutStop
        XCTAssertFalse(practice.savesHistory, "The practice phrase must not reach History")
        XCTAssertTrue(practice.publishesEditorResult)
        XCTAssertFalse(practice.hidesOverlayOnStop(isCancelled: false))

        for route in [ContentView.DictationOutputRoute.normal, .historyOnly] {
            let ended = route.whenEndedWithoutStop
            XCTAssertTrue(ended.savesHistory)
            XCTAssertFalse(ended.deliversText, "Nothing is typed when the person did not stop the recording")
            XCTAssertTrue(ended.hidesOverlayOnStop(isCancelled: false))
        }
    }

    func testRecordingOwnerFinishesWithTheRouteOfTheCurrentPage() throws {
        let root = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        let source = try String(contentsOf: root.appendingPathComponent("Sources/Fluid/ContentView.swift"), encoding: .utf8)
        let handler = try XCTUnwrap(source.components(separatedBy: "installCaptureStopHandler(id: id) {").last?
            .components(separatedBy: "guard installed else").first)
        XCTAssertTrue(handler.contains("self.currentDictationOutputRouteForHotkeyStop().whenEndedWithoutStop"))
    }
}
