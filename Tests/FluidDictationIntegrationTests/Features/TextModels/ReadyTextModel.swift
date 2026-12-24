@testable import FluidVoice_Debug
import Foundation

/// The registered text model as if it were installed and checked, so a test can open the parts of the app that need
/// one. No file is written and nothing is computed. `restore()` puts the real provider and the settings back.
@MainActor
struct ReadyTextModel {
    let provider: Provider
    private let integration: any PrivateAIIntegrationProviding
    private let settings: PichiKeptSettings

    init(readsContext: Bool = true, writesEmail: Bool = true, offersEmail: Bool = true) {
        // The first question about the provider registers the real one; it must not come after the stand-in.
        let modelID = PrivateAIProviderFeature.shared.defaultModelID
        self.integration = PrivateAIProviderRegistry.integration
        self.settings = PichiKeptSettings(\.verifiedPrivateAIModelFingerprints, \.selectedModelByProvider)
        self.provider = Provider(modelID: modelID, readsContext: readsContext, writesEmail: writesEmail, offersEmail: offersEmail)
        PrivateAIProviderRegistry.integration = self.provider
        let settings = SettingsStore.shared
        settings.verifiedPrivateAIModelFingerprints = [modelID: PrivateAIProviderFeature.verificationFingerprint(for: modelID)]
        settings.selectedModelByProvider[DictationAIPostProcessingGate.providerKey(for: PrivateAIProviderFeature.shared.providerID)] = modelID
        PrivateAIIntegrationService.invalidateInstalledModelCache()
    }

    func restore() {
        PrivateAIProviderRegistry.integration = self.integration
        self.settings.restore()
        PrivateAIIntegrationService.invalidateInstalledModelCache()
    }

    final class Provider: PrivateAIIntegrationProviding, @unchecked Sendable {
        let configuredModelID: String
        let configuredLocalModelPath: String? = nil
        let modelDirectoryURL = FileManager.default.temporaryDirectory.appendingPathComponent("ReadyTextModel", isDirectory: true)
        let isLocalRuntimeConfigured = true
        private let readsContext: Bool
        private let writes: Bool
        private let offers: Bool
        private let lock = NSLock()
        private var recorded: [String] = []

        init(modelID: String, readsContext: Bool, writesEmail: Bool, offersEmail: Bool) {
            self.configuredModelID = modelID
            self.readsContext = readsContext
            self.writes = writesEmail
            self.offers = offersEmail
        }

        /// What the app asked the model to do, in order.
        var calls: [String] {
            self.lock.withLock { self.recorded }
        }

        private func record(_ call: String) {
            self.lock.withLock { self.recorded.append(call) }
        }

        var selectedModel: PrivateAIRegisteredModel {
            PrivateAIModelRegistry.model(id: self.configuredModelID) ?? .unavailable
        }

        func expectedLocalModelURL(for model: PrivateAIRegisteredModel) -> URL {
            self.modelDirectoryURL.appendingPathComponent(model.id)
        }

        func localModelPath(for _: PrivateAIRegisteredModel) -> String? { nil }
        func isModelInstalled(_ model: PrivateAIRegisteredModel) -> Bool { model.id == self.configuredModelID }
        func shouldHandleDictation(model: String) -> Bool { model == self.configuredModelID }
        func readsDictationContext(model: String) -> Bool { self.readsContext && model == self.configuredModelID }
        func writesEmail(model: String) -> Bool { self.writes && model == self.configuredModelID }
        func offersEmail(model: String) -> Bool { self.offers && model == self.configuredModelID }
        func residencySnapshot() async throws -> MeetingResidentModel? { nil }

        func prepareModel(_ model: PrivateAIRegisteredModel, progressHandler _: PrivateAIModelDownloadProgressHandler?) async throws -> URL {
            self.expectedLocalModelURL(for: model)
        }

        func status(for _: PrivateAIIntegrationService.RuntimeConfiguration) async -> PrivateAIStatus {
            PrivateAIStatus(state: .ready, message: nil)
        }

        func loadedModelState() async -> PrivateAIIntegrationService.LoadedModelState? {
            .init(modelID: self.configuredModelID, state: .ready, message: nil)
        }

        func loadModel(_: PrivateAIRegisteredModel) async throws -> PrivateAIStatus {
            PrivateAIStatus(state: .ready, message: nil)
        }

        func unloadCachedRuntime(reason _: String) async {}
        func prewarmDictation() async { self.record("prewarm") }
        func prepareDictationForStop() async { self.record("wake") }
        func holdDictationResidency() async { self.record("hold") }
        func prewarmDictationPartial(_ partialText: String) async { self.record("partial: \(partialText)") }

        nonisolated func enhanceDictation(
            _ inputText: String,
            runtime _: PrivateAIIntegrationService.RuntimeConfiguration,
            context _: PrivateAIIntegrationService.AppContext,
            maxOutputTokens _: Int
        ) async throws -> PrivateAIIntegrationService.EnhancementResult {
            self.record("enhance: \(inputText)")
            return .init(outputText: inputText, backendKind: "test", latencyMilliseconds: 1)
        }
    }
}
