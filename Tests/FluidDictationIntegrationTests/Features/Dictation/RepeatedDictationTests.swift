import AppKit
import Combine
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: "Try again" and "Process Again" own the output like a dictation that was just stopped.
@MainActor
final class RepeatedDictationTests: XCTestCase {
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let words = "Ёжик пришёл в пять."
    private let bundleIDs: [String?] = [Bundle.main.bundleIdentifier, "org.example.aurora", "org.example.fluid.notes", nil]

    private func destination(_ target: TypingService.RecordingTargetContext? = nil) -> ContentView.RepeatedDictationTarget {
        .init(context: target, editor: .init(window: nil), appInfo: ("Synthetic", "org.example.editor", "A"), precedingText: "Start")
    }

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
            let output = ContentView.routeRepeatedDictation(self.words, to: target) { focus in
                focus.pid == target.pid && focus.element === target.element
            } deliverInApp: { _, _ in
                XCTFail("Another process owns the field")
                return nil
            }
            XCTAssertTrue(output.shouldTypeExternally)
            XCTAssertNil(output.failure)
        }
    }

    func testRepeatCapturesBeforeTheFirstSuspensionAndRefusesAnotherFieldInTheSameExternalApp() async throws {
        let first = TypingService.RecordingTargetContext(
            id: UUID(), pid: self.ownPID + 1, bundleIdentifier: nil, window: nil, element: AXUIElementCreateSystemWide()
        )
        let second = TypingService.RecordingTargetContext(
            id: UUID(), pid: first.pid, bundleIdentifier: nil, window: nil, element: AXUIElementCreateApplication(first.pid)
        )
        try await self.withDictationContentView(asr: ASRService()) { view in
            var current = first
            var captured: [UUID] = []
            var checked = false
            let work = view.performCancellableReprocess {
                captured.append(current.id)
                return self.destination(current)
            } operation: { destination in
                await Task.yield()
                let result = ContentView.routeRepeatedDictation(self.words, to: destination.context) { focus in
                    checked = true
                    XCTAssertTrue(focus.element === first.element)
                    return focus.element === current.element
                } deliverInApp: { _, _ in
                    XCTFail("This repeat started outside the app")
                    return nil
                }
                XCTAssertFalse(result.shouldTypeExternally)
                XCTAssertEqual(result.failure, .targetUnavailable)
            }
            XCTAssertEqual(captured, [first.id], "The action must bind its destination before enqueueing work")
            current = second
            await work?.value
            XCTAssertEqual(captured, [first.id])
            XCTAssertTrue(checked)
        }
    }

    func testBothRetryButtonsKeepTheFailureWhileThePreviousStopIsBusy() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let state = NotchContentState.shared
        let settings = SettingsStore.shared
        let previous = (state.onReprocessLastRequested, state.isProcessing, state.isTextDeliveryFailureVisible, settings.overlaySize)
        let failure = (state.aiProcessingFailureMessage, state.canRetryAIProcessingFailure, state.aiProcessingFailureDownloadAction, state.isAIProcessingFailureVisible)
        defer {
            (state.onReprocessLastRequested, state.isProcessing, state.isTextDeliveryFailureVisible, settings.overlaySize) = previous
            state.showAIProcessingFailure(message: failure.0, canRetry: failure.1, downloadAction: failure.2)
            state.isAIProcessingFailureVisible = failure.3
        }
        state.isProcessing = false
        state.isTextDeliveryFailureVisible = false
        settings.overlaySize = .large
        try await self.withDictationContentView(asr: ASRService()) { view in
            view.blockDictationModeSwitchForTesting(processing: true)
            var presses = 0
            state.onReprocessLastRequested = {
                presses += 1
                XCTAssertNil(view.performCancellableReprocess(capture: { self.destination() }) { _ in XCTFail("Stop still owns output") })
            }
            let notch = NotchExpandedView(audioPublisher: Empty<CGFloat, Never>().eraseToAnyPublisher())
            for overlay in [AnyView(BottomOverlayView()), AnyView(notch)] {
                state.showAIProcessingFailure()
                let host = PichiMeetingUIHost(overlay, size: NSSize(width: 640, height: 320))
                defer { host.close() }
                let expected = presses + 1
                await host.press(AppLocalization.text("Try again"))
                let delivered = await host.settle(atMost: 1) { presses == expected }
                XCTAssertTrue(delivered)
                XCTAssertEqual(presses, expected)
                XCTAssertTrue(state.isAIProcessingFailureVisible, "A refused retry must leave the button available")
            }
        }
    }

    func testImmediateEscapePreventsTheQueuedRepeatAndReleasesOutput() async throws {
        try await self.withDictationContentView(asr: ASRService()) { view in
            var runs = 0
            let work = try XCTUnwrap(view.performCancellableReprocess(capture: { self.destination() }) { _ in runs += 1 })
            XCTAssertEqual(view.pressCancelShortcutForTesting(), .cancelled)
            await work.value
            XCTAssertEqual(runs, 0)
            await view.performCancellableReprocess(capture: { self.destination() }) { _ in runs += 1 }?.value
            XCTAssertEqual(runs, 1)
        }
    }

    func testEscapeWhileStoppingAnOwnedRecordingSuppressesTheRepeat() async throws {
        let dictation = try SyntheticDictation(words: "Discarded")
        do {
            try await self.withDictationContentView(asr: dictation.asr, hasActiveMode: true) { view in
                try dictation.record(in: view)
                XCTAssertNil(view.performCancellableReprocess {
                    XCTFail("The repeat does not own this capture yet")
                    return self.destination()
                } operation: { _ in XCTFail("Unexpected repeat") })
                XCTAssertTrue(dictation.asr.isRunning)
                try dictation.reserveOutput(in: view)

                // A stale Try again must never discard live audio. Process Again still owns its normal Stop.
                let state = NotchContentState.shared
                state.showAIProcessingFailure()
                let refused = view.performCancellableReprocess(capture: { self.destination() }) { _ in XCTFail("Still recording") }
                await refused?.value
                XCTAssertTrue(state.isAIProcessingFailureVisible)
                state.clearAIProcessingFailure()
                XCTAssertNil(refused)
                guard dictation.asr.isRunning else { return XCTFail("Retry stopped the recording") }

                var events: [String] = []
                let stop = dictation.asr.audioCaptureStateDidSettle.sink {
                    events.append("stop")
                    XCTAssertEqual(view.pressCancelShortcutForTesting(), .cancelled)
                }
                defer { stop.cancel() }
                let work = view.performCancellableReprocess {
                    events.append("capture")
                    return self.destination()
                } operation: { _ in events.append("repeat") }
                await work?.value

                XCTAssertEqual(events, ["capture", "stop"])
                XCTAssertFalse(dictation.asr.isRunningOrStarting)
                XCTAssertFalse(view.ownsRecordingForTesting)
                XCTAssertNil(PrivateProfileService.shared.captureStopHandlerID)
                XCTAssertTrue(dictation.history.entries.isEmpty)
                await view.performCancellableReprocess(capture: { self.destination() }) { _ in events.append("next") }?.value
                XCTAssertEqual(events.last, "next")
            }
        } catch {
            await dictation.end()
            throw error
        }
        await dictation.end()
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
            let work = view.performCancellableReprocess(capture: { self.destination() }) { _ in
                started.fulfill()
                try? await Task.sleep(for: .seconds(20))
                wasCancelled = Task.isCancelled
            }
            await self.fulfillment(of: [started], timeout: 5)

            XCTAssertNil(view.beginDictationModeSwitchForTesting(), "A recording started now would be hidden by the repeat")
            XCTAssertEqual(view.pressCancelShortcutForTesting(), .cancelled)
            await work?.value

            XCTAssertTrue(wasCancelled, "Without the cancellation the text is still typed after Escape")
            XCTAssertEqual(view.dictationModeSwitchStateForTesting.mode, "none")
        }
    }

    func testARepeatWaitsForADictationThatIsStillProcessed() async throws {
        let asr = ASRService()
        try await self.withDictationContentView(asr: asr) { view in
            var runs = 0
            var captures = 0
            let repeatOnce = { () -> Task<Void, Never>? in
                view.performCancellableReprocess {
                    captures += 1
                    return self.destination()
                } operation: { _ in runs += 1 }
            }
            view.blockDictationModeSwitchForTesting(processing: true)
            XCTAssertNil(repeatOnce())
            XCTAssertEqual(runs, 0, "Both would type into the same field")

            view.blockDictationModeSwitchForTesting(savingCancellation: true)
            XCTAssertNil(repeatOnce())
            XCTAssertEqual(runs, 0)

            view.blockDictationModeSwitchForTesting()
            asr.configureDictationModeSwitchForTesting(ownedLease: nil, starting: true)
            XCTAssertNil(repeatOnce())
            asr.configureDictationModeSwitchForTesting(ownedLease: nil)
            XCTAssertEqual(runs, 0, "A starting recording still owns the field")

            XCTAssertEqual(captures, 0, "A refused repeat must not read any field")
            await repeatOnce()?.value
            await repeatOnce()?.value
            XCTAssertEqual(captures, 2)
            XCTAssertEqual(runs, 2, "A finished repeat releases the output")
        }
    }
}
