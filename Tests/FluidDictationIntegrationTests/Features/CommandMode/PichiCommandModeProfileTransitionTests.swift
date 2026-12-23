@testable import FluidVoice_Debug
import XCTest

/// Pichi: Command Mode drops everything the previous private profile left in memory before a profile
/// switch, and a follow-up typed while a turn runs is refused without touching the conversation.
@MainActor
final class PichiCommandModeProfileTransitionTests: XCTestCase {
    func testProfileTransitionClearsTheConversationAndPendingWork() async throws {
        let service = CommandModeService()
        service.conversationHistory = [.init(role: .user, content: "private request"),
                                       .init(role: .assistant, content: "private answer")]
        service.pendingCommand = .init(id: "call-1", command: "ls", workingDirectory: "/tmp", purpose: "list")
        service.streamingText = "private partial"
        service.currentStep = .thinking("private plan")
        service.isProcessing = true

        try await service.prepareForPrivateProfileTransition()

        XCTAssertEqual(service.conversationHistory, [])
        XCTAssertNil(service.pendingCommand)
        XCTAssertNil(service.currentStep)
        XCTAssertNil(service.currentChatID)
        XCTAssertEqual(service.streamingText, "")
        XCTAssertFalse(service.isProcessing, "A retired turn no longer blocks the next profile")
    }

    func testFollowUpIsRefusedWhileATurnIsRunning() async {
        let service = CommandModeService()
        service.conversationHistory = [.init(role: .user, content: "first request")]
        service.isProcessing = true

        let accepted = await service.processFollowUpCommand("second request")

        XCTAssertFalse(accepted)
        XCTAssertEqual(service.conversationHistory.map(\.content), ["first request"],
                       "A refused follow-up adds nothing to the conversation")
        XCTAssertTrue(service.isProcessing)
    }
}
