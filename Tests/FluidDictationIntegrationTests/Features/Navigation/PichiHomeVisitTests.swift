import AppKit
import AVFoundation
import Combine
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the main window keeps its pages, and a page behind the open one is drawn again whenever a state it follows is
/// published. Opening a page asks and sets the same things every time, so only what has changed may be published.
@MainActor
final class PichiHomeVisitTests: XCTestCase {
    private var model = SettingsStore.SpeechModel.gigaam

    override func setUp() async throws {
        self.model = SettingsStore.shared.selectedSpeechModel
        SettingsStore.shared.selectedSpeechModel = .gigaam
        await AudioStartupGate.shared.scheduleOpenAfterInitialUISettled(delayNanoseconds: 0)
        await AudioStartupGate.shared.waitUntilOpen()
    }

    override func tearDown() async throws {
        SettingsStore.shared.selectedSpeechModel = self.model
    }

    func testTheSameAnswerAboutTheModelIsNotPublishedAgain() async {
        let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        await service.checkIfModelsExistAsync()
        let answer = service.modelsExistOnDisk
        var changes = 0
        let observation = service.objectWillChange.sink { _ in changes += 1 }
        defer { observation.cancel() }

        await service.checkIfModelsExistAsync()
        XCTAssertEqual(changes, 0, "Nothing changed, so no page is drawn again")

        service.modelsExistOnDisk = !answer
        changes = 0
        await service.checkIfModelsExistAsync()
        XCTAssertEqual(service.modelsExistOnDisk, answer)
        XCTAssertEqual(changes, 1, "A changed answer is published")
    }

    func testAnotherVisitToHomePublishesOnlyWhatChanged() async throws {
        let service = AppServices.shared.asr
        let permission = AVCaptureDevice.authorizationStatus(for: .audio)
        let another: AVAuthorizationStatus = permission == .restricted ? .denied : .restricted
        defer { service.micStatus = permission }

        let frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        let window = NSWindow(contentRect: frame.offsetBy(dx: -10_000, dy: -10_000), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: frame)
        window.contentView = container
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        let page = NSHostingView(rootView: WelcomeView(
            meetingHistory: MeetingHistorySnapshot { [] }, selectedSidebarItem: .constant(.welcome), requestedMeetingRoute: .constant(nil),
            accessibilityEnabled: true, openAccessibilitySettings: {}, openFluidIntelligenceDemo: {}, openShortcutSettings: {}
        ).environmentObject(AppServices.shared).appTheme(.light))
        page.frame = frame

        // The main window keeps a page outside the window and puts the same one back for the next visit.
        func visit(until isDone: () -> Bool) async throws {
            page.removeFromSuperview()
            try await Task.sleep(for: .milliseconds(100))
            container.addSubview(page)
            let deadline = Date().addingTimeInterval(10)
            while !isDone(), Date() < deadline {
                container.layoutSubtreeIfNeeded()
                container.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        // A visit does ask again: a wrong answer is put right, on the first visit and on a later one.
        for _ in 0..<2 {
            service.micStatus = another
            service.modelsExistOnDisk.toggle()
            let wrong = service.modelsExistOnDisk
            try await visit { service.micStatus == permission && service.modelsExistOnDisk != wrong }
            XCTAssertEqual(service.micStatus, permission)
            XCTAssertNotEqual(service.modelsExistOnDisk, wrong)
        }

        var published: [String] = []
        let observations = [
            service.$micStatus.dropFirst().sink { published.append("microphone \($0.rawValue)") },
            service.$modelsExistOnDisk.dropFirst().sink { published.append("model \($0)") },
        ]
        defer { observations.forEach { $0.cancel() } }
        let end = Date().addingTimeInterval(1.5)
        try await visit { Date() > end }
        XCTAssertEqual(published, [], "The same answers redraw no other page")
    }

    /// Every change of page sets the mode of the recording indicator, and Home follows the indicator's state.
    func testTheSameIndicatorModeIsNotPublishedAgain() {
        let overlay = NotchOverlayManager.shared
        let state = NotchContentState.shared
        let before = (mode: state.mode, picker: state.promptPickerMode)
        defer { (state.mode, state.promptPickerMode) = before }
        overlay.setMode(.dictation)
        var changes = 0
        let observation = state.objectWillChange.sink { _ in changes += 1 }
        defer { observation.cancel() }

        overlay.setMode(.dictation)
        XCTAssertEqual(changes, 0, "Another page keeps the mode, so Home is not drawn again")

        overlay.setMode(.edit)
        XCTAssertEqual(state.mode, .edit)
        XCTAssertEqual(state.promptPickerMode, .edit)
        overlay.setMode(.command)
        XCTAssertEqual(state.mode, .command)
        XCTAssertEqual(state.promptPickerMode, .edit, "A command keeps the prompt that was chosen")
        overlay.setMode(.dictation)
        XCTAssertEqual(state.mode, .dictation)
        XCTAssertEqual(state.promptPickerMode, .dictate)

        // The state can get another mode while the indicator is shown or hidden; the next call puts it right.
        state.mode = .edit
        overlay.setMode(.dictation)
        XCTAssertEqual(state.mode, .dictation)
    }
}
