import Foundation

// Pichi check of the step limit in Command Mode follow-ups. It extends the probe type of
// CommandCancellationTests.swift, a parent file, and runs from the same runner.
extension CommandCancellationTests {
    /// The message at the limit invites the person to continue, so the next follow-up must reach the model.
    static func followUpAfterTheStepLimitStartsANewRequest() async {
        let service = self.fixture()
        LLMClient.shared.delay = false
        LLMClient.shared.responses = Array(repeating: .tool, count: 20)
        await service.processUserCommand("long task")
        let requestsAtLimit = LLMClient.shared.configs.count
        self.check(requestsAtLimit == 20 && service.conversationHistory.last?.content.hasPrefix("Reached maximum steps limit") == true,
                   "One request must still stop at the step limit")

        let accepted = await service.processFollowUpCommand("continue")
        self.check(accepted && LLMClient.shared.configs.count == requestsAtLimit + 1 && service.conversationHistory.last?.content == "Done",
                   "A follow-up after the step limit never reached the model")
    }
}
