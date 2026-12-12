import Foundation

// Pichi checks of Command Mode's retry when a model turns down an image. They extend the probe type of
// CommandCancellationTests.swift, a parent file, and run from the same runner.
extension CommandCancellationTests {
    /// The probe's settings double selects this model at this endpoint.
    static let imageRetryModel = "fake"
    static let imageRetryEndpoint = "https://fake.invalid"

    /// What LLMClient throws when a registered cloud provider (GigaChat, Yandex) turns down an image: the
    /// status and the outward error, whose text replaces the provider's hidden reply.
    static var hiddenCloudImageRejection: ModelImageRejection {
        ModelImageRejection(status: 400, outwardError: HiddenCloudReplyError(status: 400))
    }

    /// `callLLM` has two clauses that retry without the image, each reached by its own error. The parent's
    /// clause reads the rejection in a reply it can see; Pichi's clause takes the rejection LLMClient found in a
    /// hidden cloud reply. With an image in the conversation, each records the model as text-only for the
    /// endpoint, tells the user, and sends the request once more without the image; that answer ends the turn.
    static func imageRejectionIsRetriedOnceWithoutTheImage() async {
        let language = UserDefaults.standard.string(forKey: PichiInterfaceLanguage.defaultsKey)
        defer {
            UserDefaults.standard.set(language, forKey: PichiInterfaceLanguage.defaultsKey)
            self.forgetImageSupport()
        }
        let clauses: [(name: String, error: any Error)] = [
            ("Readable reply", LLMError.httpError(400, #"{"error":{"message":"This model does not support image input"}}"#)),
            ("Hidden cloud reply", self.hiddenCloudImageRejection),
        ]
        let request = "What is on this screenshot?"
        let answer = "Done: I answered from your words alone."
        let notice = "fake can't view images, so I can't see your screen with it. Pick a model that supports images in Command Mode to use screenshots."
        for (clause, rejection) in clauses {
            let service = self.fixture()
            UserDefaults.standard.set("en", forKey: PichiInterfaceLanguage.defaultsKey)
            self.forgetImageSupport()
            LLMClient.shared.delay = false
            LLMClient.shared.delayOnCallNumber = 1
            LLMClient.shared.responses = [.init(content: answer, thinking: nil, toolCalls: [])]
            let image = CommandImageAttachment(jpeg: Data("synthetic screenshot".utf8), width: 4, height: 3)
            let task = Task { await service.processUserCommand(request, image: image) }
            await self.waitFor { LLMClient.shared.pending != nil }
            self.check(self.imageURLs(LLMClient.shared.configs[0]) == [image.dataURL],
                       "\(clause): the first request must carry the attached image")
            LLMClient.shared.pending?.resume(throwing: rejection)
            await task.value

            let requests = LLMClient.shared.configs
            let retry = requests.count == 2 ? requests[1] : nil
            self.check(requests.count == 2, "\(clause): the rejection must lead to exactly one more request")
            self.check(retry.map { self.imageURLs($0).isEmpty } == true, "\(clause): the retried request must carry no image part")
            let retriedText = retry?.messages.contains { $0["role"] as? String == "user" && $0["content"] as? String == request }
            self.check(retriedText == true, "\(clause): the retried request must still send the user's words")

            let noticeShown = service.conversationHistory.contains { $0.role == .assistant && $0.content == notice }
            let noticeInNotch = NotchContentState.shared.commandConversationHistory.contains(.init(role: .status, content: notice))
            self.check(noticeShown && noticeInNotch, "\(clause): the conversation must say that the named model can't view images")
            let recorded = ModelImageSupport.shared.isSupported(self.imageRetryModel, baseURL: self.imageRetryEndpoint)
            let otherEndpoint = ModelImageSupport.shared.isSupported(self.imageRetryModel, baseURL: "https://other.invalid")
            self.check(recorded == false && otherEndpoint == nil,
                       "\(clause): the model must be recorded as text-only for the endpoint that rejected the image")

            let shown = service.conversationHistory.map(\.content)
            let saved = ChatHistoryStore.shared.currentSession?.messages.map(\.content)
            self.check(shown == [request, notice, answer] && saved == shown,
                       "\(clause): the second response must end the turn in the shown and saved conversation")
            let settled = !service.isProcessing && service.currentStep == .completed(true)
                && service.conversationHistory.last?.stepType == .success && TerminalService.executed.isEmpty
            let noFailure = DebugLogger.shared.errors == 0 && NotificationService.failures == 0
            let notchDone = NotchContentState.shared.commandConversationHistory.last == .init(role: .assistant, content: answer)
                && !NotchContentState.shared.processing && NotchOverlayManager.shared.shows == 1
            self.check(settled && noFailure && notchDone, "\(clause): the turn must complete normally, without a failure")
        }
    }

    /// The same hidden rejection for a request without an image is not retried. It fails the turn exactly like
    /// the hidden HTTP error it presents as, which is what LLMClient throws for that reply to a text-only request.
    static func hiddenImageRejectionWithoutAnImageIsNotRetried() async {
        defer { self.forgetImageSupport() }
        let today = await self.failedTurnWithoutImage(throwing: HiddenCloudReplyError(status: 400))
        let rejected = await self.failedTurnWithoutImage(throwing: self.hiddenCloudImageRejection)
        self.check(rejected.requests == 1, "A rejection of a request without an image must not be retried")
        self.check(rejected.textOnly == nil, "A rejection of a request without an image must not record the model as text-only")
        // The exact conversation also rules out the notice, in whichever interface language it would appear.
        self.check(rejected.contents == ["Summarize the last command", "Error: HTTP 400: Cloud provider request failed."]
            && rejected.steps == [.normal, .failure] && !rejected.processing,
            "A rejection of a request without an image must end the turn with the hidden error's text and no notice")
        self.check(rejected == today, "A rejection of a request without an image must fail exactly like the hidden HTTP error")
    }

    private static func failedTurnWithoutImage(throwing error: any Error) async -> FailedTurn {
        let service = self.fixture()
        self.forgetImageSupport()
        LLMClient.shared.delay = false
        LLMClient.shared.delayOnCallNumber = 1
        let task = Task { await service.processUserCommand("Summarize the last command") }
        await self.waitFor { LLMClient.shared.pending != nil }
        self.check(self.imageURLs(LLMClient.shared.configs[0]).isEmpty, "A request without an image must carry no image part")
        LLMClient.shared.pending?.resume(throwing: error)
        await task.value
        return FailedTurn(
            requests: LLMClient.shared.configs.count,
            roles: service.conversationHistory.map(\.role),
            contents: service.conversationHistory.map(\.content),
            steps: service.conversationHistory.map(\.stepType),
            saved: ChatHistoryStore.shared.currentSession?.messages.map(\.content) ?? [],
            notch: NotchContentState.shared.commandConversationHistory.map { "\($0.role): \($0.content)" },
            loggedErrors: DebugLogger.shared.errors,
            notifications: NotificationService.failures,
            expandedOutputs: NotchOverlayManager.shared.shows,
            textOnly: ModelImageSupport.shared.isSupported(self.imageRetryModel, baseURL: self.imageRetryEndpoint),
            processing: service.isProcessing
        )
    }

    /// The image URLs a request sends in the content parts of its messages.
    static func imageURLs(_ config: LLMClient.Config) -> [String] {
        config.messages.flatMap { $0["content"] as? [[String: Any]] ?? [] }
            .filter { $0["type"] as? String == "image_url" }
            .map { ($0["image_url"] as? [String: Any])?["url"] as? String ?? "" }
    }

    /// ModelImageSupport keeps what it learns under this key in the probe's in-memory defaults. Each scenario
    /// starts with the model's image support unknown, as for a model that its provider's listing does not describe.
    static func forgetImageSupport() {
        UserDefaults.standard.removeObject(forKey: "ModelImageSupportByEndpoint")
    }
}

/// What a failed turn leaves for the user and in the app, to compare two failures.
private struct FailedTurn: Equatable {
    let requests: Int
    let roles: [CommandModeService.Message.Role]
    let contents: [String]
    let steps: [CommandModeService.Message.StepType]
    let saved: [String]
    let notch: [String]
    let loggedErrors: Int
    let notifications: Int
    let expandedOutputs: Int
    let textOnly: Bool?
    let processing: Bool
}

/// Stands for the outward error LLMClient shows for a registered cloud provider: the status with a fixed
/// text in place of the provider's reply.
private struct HiddenCloudReplyError: LocalizedError {
    let status: Int
    var errorDescription: String? { "HTTP \(self.status): Cloud provider request failed." }
}
