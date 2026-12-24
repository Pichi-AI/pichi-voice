@testable import FluidVoice_Debug
import Foundation

/// A provider of on-device text models with the models a test wants; without any it is a build that has none.
/// A test puts it in `PrivateAIProviderRegistry.feature` and puts the registered provider back afterwards.
struct StandInTextModels: PrivateAIProviderFeatureProviding {
    let models: [PrivateAIRegisteredModel]
    /// The model that suits any Mac best, if there is one. The pages take it from the default model.
    var recommendedID: String?
    let includesUpcomingModels = false
    var isAvailable: Bool { !self.models.isEmpty }
    var providerID: String { self.models.isEmpty ? "none" : "stand-in" }
    let providerName = "Stand-in"
    let promptSelectionID = "stand-in"
    var defaultModelID: String { self.recommendedID ?? self.models.first?.id ?? "" }
    let selectedModelDefaultsKey = "StandInTextModelsModel"
    let localModelPathDefaultsKey = "StandInTextModelsPath"
    let prefixCacheDefaultsKey = "StandInTextModelsPrefixCache"
    let boostDefaultsKey = "StandInTextModelsBoost"
    let modelDirectoryName = "StandInTextModels"

    func modelIDs() -> [String] { self.models.map(\.id) }
    func model(id: String) -> PrivateAIRegisteredModel? { self.models.first { $0.id == id } }
    func canonicalModelID(for id: String) -> String? { self.model(id: id)?.id }
    func isKnownModelID(_ id: String) -> Bool { self.model(id: id) != nil }
    func recommendedModelID(for _: PrivateAIModelTask, on _: PrivateAIMacHardware) -> String? { self.recommendedID }

    /// A model that names the languages it knows. Its download is offered only if `isOffered`, and no test may start it.
    static func model(_ name: String, languages: [String], memoryGB: Int = 8, isOffered: Bool = false) -> PrivateAIRegisteredModel {
        PrivateAIRegisteredModel(
            displayName: name, detail: "", isEnabled: true, parameterCount: "", recommendedMemoryGB: memoryGB,
            artifact: PrivateAIModelArtifact(
                identifier: name, filename: name, downloadURL: isOffered ? URL(string: "https://models.invalid/\(name)") : nil,
                sha256: isOffered ? "0" : nil, byteCount: isOffered ? 1_000_000_000 : nil, version: nil
            ),
            supportedLanguageIDs: languages
        )
    }
}
