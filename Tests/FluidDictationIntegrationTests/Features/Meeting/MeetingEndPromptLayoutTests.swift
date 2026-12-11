import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class MeetingEndPromptLayoutTests: XCTestCase {
    func testLocalizedLabelsDetermineTheNaturalWidthOfThePrompt() {
        let controller = MeetingStillRecordingNudgeController()
        func idealSize(_ language: PichiInterfaceLanguage) -> NSSize {
            let view = MeetingStillRecordingNudgeContent(controller: controller)
                .appTheme(.dark)
                .environment(\.locale, language.locale)
            return NSHostingView(rootView: view).fittingSize
        }

        let english = idealSize(.english)
        let russian = idealSize(.russian)
        XCTAssertGreaterThanOrEqual(english.width, MeetingStillRecordingNudgeController.panelSize.width)
        XCTAssertGreaterThan(russian.width, english.width, "Both Russian actions and the status need to fit on the same row.")
        XCTAssertEqual(russian.height, english.height, accuracy: 1)
    }

    func testPresentedWindowFitsItsRussianContentAndStaysCentered() throws {
        let previousLanguage = ProcessInfo.processInfo.environment["PICHI_INTERFACE_LANGUAGE"]
        setenv("PICHI_INTERFACE_LANGUAGE", "ru", 1)
        defer {
            if let previousLanguage { setenv("PICHI_INTERFACE_LANGUAGE", previousLanguage, 1) }
            else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }

        let controller = MeetingStillRecordingNudgeController()
        controller.shouldContinueCountdown = { _ in true }
        addTeardownBlock { @MainActor in try await controller.prepareForPrivateProfileTransition() }

        let existing = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        controller.present(sessionID: UUID())
        defer { controller.hide() }
        let panel = try XCTUnwrap(NSApplication.shared.windows.compactMap { $0 as? MeetingFloatingCaptionsPanel }
            .first { !existing.contains(ObjectIdentifier($0)) })
        let content = try XCTUnwrap(panel.contentView)
        let screen = try XCTUnwrap(panel.screen)
        XCTAssertGreaterThan(panel.frame.width, MeetingStillRecordingNudgeController.panelSize.width)
        XCTAssertEqual(panel.frame.width, content.fittingSize.width, accuracy: 1)
        XCTAssertEqual(panel.frame.height, content.fittingSize.height, accuracy: 1)
        XCTAssertEqual(panel.frame.midX, screen.visibleFrame.midX, accuracy: 1)
    }
}
