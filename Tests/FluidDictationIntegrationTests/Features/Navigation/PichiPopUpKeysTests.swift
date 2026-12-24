@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: a form in a pop-up answers to Return and Escape as it would in a sheet. The page that opens the pop-up is on
/// screen already, so it asks for the window during its own update.
@MainActor
final class PichiPopUpKeysTests: XCTestCase {
    private final class Model: ObservableObject {
        @Published var isOpen = false
        var answers: [String] = []
    }

    private struct Page: View {
        @ObservedObject var model: Model

        var body: some View {
            Color.clear.fluidPopup(isPresented: self.$model.isOpen, dismissesOnOutsideClick: false) {
                HStack {
                    Button("Cancel") { self.answer("cancel") }.keyboardShortcut(.cancelAction)
                    Button("Save") { self.answer("save") }.keyboardShortcut(.defaultAction)
                }
            }
        }

        private func answer(_ name: String) {
            self.model.answers.append(name)
            self.model.isOpen = false
        }
    }

    func testReturnAndEscapeReachTheButtonsOfAPopUp() async throws {
        let model = Model()
        let host = PichiMeetingUIHost(Page(model: model), size: NSSize(width: 1000, height: 800))
        defer { host.close() }
        await host.settle(timeout: 0.3)
        for (code, characters, answer) in [(UInt16(36), "\r", "save"), (53, "\u{1b}", "cancel")] {
            model.answers = []
            model.isOpen = true
            let opened = await host.openedWindow()
            let popUp = try XCTUnwrap(opened, "The pop-up opens")
            let key = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: popUp.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
            ))
            let isTaken = await host.settle(timeout: 5) { popUp.performKeyEquivalent(with: key) }
            XCTAssertTrue(isTaken, "The pop-up takes the key of \(answer)")
            XCTAssertEqual(model.answers, [answer])
            let isClosed = await host.settle(timeout: 5) { host.popUp == nil }
            XCTAssertTrue(isClosed, "The answer closes the pop-up")
            XCTAssertFalse(host.window.performKeyEquivalent(with: key), "The page behind keeps none of its keys")
            XCTAssertEqual(model.answers, [answer])
        }
    }
}
