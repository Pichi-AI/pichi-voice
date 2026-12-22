@testable import FluidVoice_Debug
import XCTest

/// Pichi: a command spoken while Command Mode cannot take it used to disappear. Its words stay on a card that says why.
@MainActor
final class SpokenCommandRefusalTests: XCTestCase {
    private let waiting = CommandModeService.PendingCommand(id: "typed", command: "rm report.txt", workingDirectory: nil, purpose: nil)

    override func tearDown() async throws {
        DeliveryFailureOverlayController.shared.hide()
        try await super.tearDown()
    }

    private func assertKept(_ words: String, reason: String, line: UInt = #line, prepare: @escaping (CommandModeService) -> Void) async throws {
        try await self.withDictationContentView(asr: ASRService()) { view in
            var messages = 0
            let service = await view.speakCommandForTesting(words) {
                prepare($0)
                messages = $0.conversationHistory.count
            }
            let card = try XCTUnwrap(DeliveryFailureOverlayController.shared.presentedForTesting, "The words need a place", line: line)
            XCTAssertEqual(card.kind, .commandNotSent(reason), line: line)
            XCTAssertEqual(card.transcript, words, line: line)
            XCTAssertEqual(service.conversationHistory.count, messages, "Nothing was sent", line: line)
        }
    }

    func testACommandSpokenOverOneThatAwaitsApprovalKeepsItsWordsAndTheProposal() async throws {
        var service: CommandModeService?
        try await self.assertKept("Open the folder", reason: "Command Awaiting Approval") {
            $0.pendingCommand = self.waiting
            service = $0
        }
        XCTAssertEqual(service?.pendingCommand?.id, "typed", "The typed request still waits for its answer")
        service?.pendingCommand = nil
    }

    func testACommandSpokenWhileAnotherRunsKeepsItsWords() async throws {
        try await self.assertKept("Open the folder", reason: "The previous command is still running") { $0.isProcessing = true }
    }

    func testTheCardExplainsItselfInRussianAndPromisesNoHistory() {
        let kind = DeliveryFailureOverlayController.Kind.commandNotSent("The previous command is still running")
        XCTAssertEqual(AppLocalization.text(kind.title, language: .russian, bundle: .main), "Предыдущая команда ещё выполняется")
        XCTAssertEqual(AppLocalization.text(kind.footnote, language: .russian, bundle: .main), "Команда не отправлена.")
        XCTAssertFalse(kind.offersAccessibilitySettings)
        XCTAssertEqual(DeliveryFailureOverlayController.Kind.pasteNotLanded.footnote, "Your transcript is saved.")
    }
}
