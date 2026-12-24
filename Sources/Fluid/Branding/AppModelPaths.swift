import Foundation
#if canImport(FluidAudio)
import FluidAudio

/// Reuse dependency folder names without sharing its mutable model directory with FluidVoice.
nonisolated enum AppModelPaths {
    static func parakeet(for version: AsrModelVersion = .v3) -> URL {
        AppBrand.modelsDirectory.appendingPathComponent(AsrModels.defaultCacheDirectory(for: version).lastPathComponent, isDirectory: true)
    }
}
#endif

/// The library's folder also holds FluidVoice's copies of these models. Removing a model here must not remove them.
nonisolated extension CohereV2SpeechModelCatalog {
    static func defaultModelsDirectory() -> URL? { AppBrand.modelsDirectory }
}
