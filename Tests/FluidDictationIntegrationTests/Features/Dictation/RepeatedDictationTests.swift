import AppKit
@testable import FluidVoice_Debug
import XCTest

/// Pichi: "Try again" and "Process Again" own the output like a dictation that was just stopped.
@MainActor
final class RepeatedDictationTests: XCTestCase {
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let words = "Ёжик пришёл в пять."
    private let bundleIDs: [String?] = [Bundle.main.bundleIdentifier, "org.example.aurora", "org.example.fluid.notes", nil]

    func testRepeatDeliversOnceToOurCapturedEditorRegardlessOfBrand() {
        // Opaque handles only. No Accessibility reads or keyboard events.
        let element = AXUIElementCreateApplication(self.ownPID)
        let window = AXUIElementCreateSystemWide()
        for bundleID in self.bundleIDs {
            let target = TypingService.RecordingTargetContext(
                id: UUID(), pid: self.ownPID, bundleIdentifier: bundleID, window: window, element: element
            )
            var inserted: [String] = []
            let output = ContentView.routeRepeatedDictation(self.words, to: target) { text, focus in
                inserted.append(text)
                XCTAssertEqual(focus?.pid, self.ownPID)
                XCTAssertTrue(focus?.window === window)
                XCTAssertTrue(focus?.element === element)
                return nil
            }
            XCTAssertEqual(inserted, [self.words])
            XCTAssertFalse(output.shouldTypeExternally, "The editor already took the words")
            XCTAssertNil(output.failure)
        }
    }

    func testRepeatKeepsTheEditorsRefusalWithoutTryingExternalTyping() {
        let target = TypingService.RecordingTargetContext(
            id: UUID(), pid: self.ownPID, bundleIdentifier: nil, window: nil, element: nil
        )
        let output = ContentView.routeRepeatedDictation(self.words, to: target) { text, focus in
            XCTAssertNil(focus)
            return DictationTextTarget.deliver(text, recordingFocus: focus, window: nil)
        }
        XCTAssertEqual(output.failure, .noEditableTarget)
        XCTAssertFalse(output.shouldTypeExternally)
    }

    func testAnotherProcessRemainsExternalEvenWithTheSameBundleID() {
        for bundleID in self.bundleIDs {
            let target = TypingService.RecordingTargetContext(
                id: UUID(), pid: self.ownPID + 1, bundleIdentifier: bundleID, window: nil, element: AXUIElementCreateSystemWide()
            )
            let output = ContentView.routeRepeatedDictation(self.words, to: target) { _, _ in
                XCTFail("Another process owns the field")
                return nil
            }
            XCTAssertTrue(output.shouldTypeExternally)
            XCTAssertNil(output.failure)
        }
    }

    func testExternalPIDAloneDoesNotAuthorizeWritingToANewField() {
        let target = TypingService.RecordingTargetContext(
            id: UUID(), pid: self.ownPID + 1, bundleIdentifier: nil, window: nil, element: nil
        )
        let output = ContentView.routeRepeatedDictation(self.words, to: target) { _, _ in
            XCTFail("A missing external field cannot become an internal one")
            return nil
        }
        XCTAssertFalse(output.shouldTypeExternally)
        XCTAssertEqual(output.failure, .targetUnavailable)
    }

    func testRepeatWithoutACapturedTargetCannotTypeIntoANewField() {
        let output = ContentView.routeRepeatedDictation(self.words, to: nil) { _, _ in
            XCTFail("There was no captured field")
            return nil
        }
        XCTAssertFalse(output.shouldTypeExternally)
        XCTAssertEqual(output.failure, .targetRestoreFailed)
    }

    func testEscapeEndsARepeatedDictationAndANewRecordingWaitsForIt() async throws {
        let asr = ASRService()
        try await self.withDictationContentView(asr: asr) { view in
            let started = self.expectation(description: "The repeat runs")
            var wasCancelled = false
            let work = Task { @MainActor in
                await view.reprocessForTesting {
                    started.fulfill()
                    try? await Task.sleep(for: .seconds(20))
                    wasCancelled = Task.isCancelled
                }
            }
            await self.fulfillment(of: [started], timeout: 5)

            XCTAssertNil(view.beginDictationModeSwitchForTesting(), "A recording started now would be hidden by the repeat")
            XCTAssertEqual(view.pressCancelShortcutForTesting(), .cancelled)
            await work.value

            XCTAssertTrue(wasCancelled, "Without the cancellation the text is still typed after Escape")
            XCTAssertEqual(view.dictationModeSwitchStateForTesting.mode, "none")
        }
    }

    func testARepeatWaitsForADictationThatIsStillProcessed() async throws {
        let asr = ASRService()
        try await self.withDictationContentView(asr: asr) { view in
            var runs = 0
            view.blockDictationModeSwitchForTesting(processing: true)
            await view.reprocessForTesting { runs += 1 }
            XCTAssertEqual(runs, 0, "Both would type into the same field")

            view.blockDictationModeSwitchForTesting(savingCancellation: true)
            await view.reprocessForTesting { runs += 1 }
            XCTAssertEqual(runs, 0)

            view.blockDictationModeSwitchForTesting()
            asr.configureDictationModeSwitchForTesting(ownedLease: nil, starting: true)
            await view.reprocessForTesting { runs += 1 }
            asr.configureDictationModeSwitchForTesting(ownedLease: nil)
            XCTAssertEqual(runs, 0, "A starting recording still owns the field")

            await view.reprocessForTesting { runs += 1 }
            await view.reprocessForTesting { runs += 1 }
            XCTAssertEqual(runs, 2, "A finished repeat releases the output")
        }
    }
}
