import ApplicationServices
import Carbon.HIToolbox
@testable import FluidVoice_Debug
import os
import XCTest

/// The parent's tests need secure input off. It belongs to the whole Mac, so nine of them failed
/// while any app had a focused password field.
extension DictationContextCaptureTests {
    override func setUp() {
        super.setUp()
        PichiSecureInput.stateForTesting.withLock { $0 = false }
    }

    override func tearDown() {
        PichiSecureInput.stateForTesting.withLock { $0 = nil }
        super.tearDown()
    }
}

@MainActor
final class DictationContextSecureInputTests: XCTestCase {
    override func tearDown() {
        PichiSecureInput.stateForTesting.withLock { $0 = nil }
        super.tearDown()
    }

    func testDictationReadsNothingWhileSecureInputIsOn() async {
        let ordinary = await self.dictationRead(secureInput: false)
        XCTAssertEqual(ordinary.context?.textBeforeCursor, "Text before the cursor")
        XCTAssertEqual(ordinary.context?.screenText, ["Name on the screen"])
        XCTAssertEqual(ordinary.reads, ["field", "cursor", "window", "screen"])

        let secure = await self.dictationRead(secureInput: true)
        XCTAssertNil(secure.context)
        XCTAssertEqual(secure.reads, [])
    }

    func testEditModeReadsNothingWhileSecureInputIsOn() async {
        let ordinary = await self.editModeRead(secureInput: false)
        XCTAssertEqual(ordinary.context?.windowLines?.map(\.text), ["Line on the screen"])
        XCTAssertEqual(Set(ordinary.reads), ["field", "window", "screen"])

        let secure = await self.editModeRead(secureInput: true)
        XCTAssertNil(secure.context)
        XCTAssertEqual(secure.reads, [])
    }

    /// The event tap does not see keys while a password field has the focus, so a message spoken to an app that
    /// reuses one field for every chat is inserted without pressing Send.
    func testSpokenSendForgetsWhatItSawOnceSecureInputWasOn() {
        PichiSecureInput.stateForTesting.withLock { $0 = false }
        let monitor = SecureInputMonitor()
        let startedAt = monitor.start(enabled: true, isRecording: true)
        defer { monitor.stop(startedAt: startedAt) }
        XCTAssertNotNil(monitor.clearSince())
        PichiSecureInput.stateForTesting.withLock { $0 = true }
        XCTAssertNil(monitor.clearSince())
        PichiSecureInput.stateForTesting.withLock { $0 = false }
        XCTAssertGreaterThan(monitor.clearSince() ?? 0, startedAt, "Only what came after the password field counts")
    }

    func testMacOSIsAskedWhenNoTestChoseAState() {
        XCTAssertEqual(FluidVoice_Debug.IsSecureEventInputEnabled(), Carbon.IsSecureEventInputEnabled())
    }

    private typealias Outcome = (context: DictationTypingContext?, reads: [String])

    /// A window whose text the app does not report, so the reader goes on to the screenshot.
    private nonisolated static var emptyWindow: DictationContextReader.ElementText {
        .init(role: "AXWindow", isSecure: false, texts: [], frame: nil, children: [], hasCompletePrivacyMetadata: true)
    }

    private var request: DictationContextReader.Request {
        .init(
            pid: 999_999,
            bundleID: "test.context",
            window: AXUIElementCreateApplication(999_999),
            element: AXUIElementCreateApplication(999_999),
            textBeforeCursor: nil,
            isEnabled: true
        )
    }

    private func dictationRead(secureInput: Bool) async -> Outcome {
        PichiSecureInput.stateForTesting.withLock { $0 = secureInput }
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let context = await DictationContextReader.read(
            self.request,
            readFocusedPrivacy: { _ in reads.withLock { $0.append("field") }; return true },
            readCursor: { _ in reads.withLock { $0.append("cursor") }; return "Text before the cursor" },
            readElement: { _ in reads.withLock { $0.append("window") }; return Self.emptyWindow },
            recognizeWindow: { _, _ in reads.withLock { $0.append("screen") }; return ["Name on the screen"] }
        )
        return (context, reads.withLock { $0 })
    }

    private func editModeRead(secureInput: Bool) async -> Outcome {
        PichiSecureInput.stateForTesting.withLock { $0 = secureInput }
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let line = EditModeWindowLine(text: "Line on the screen", x: 10, y: 20, width: 100, height: 14)
        let context = await DictationContextReader.readWindowLines(
            self.request,
            readFocusedPrivacy: { _ in reads.withLock { $0.append("field") }; return true },
            readElement: { _ in reads.withLock { $0.append("window") }; return Self.emptyWindow },
            recognizeWindow: { _, _ in reads.withLock { $0.append("screen") }; return [line] }
        )
        return (context, reads.withLock { $0 })
    }
}
