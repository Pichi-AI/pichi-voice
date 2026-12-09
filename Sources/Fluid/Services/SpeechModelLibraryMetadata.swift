import Foundation

/// Relative product scores shared by speech model cards and sorting, not measured WER.
typealias SpeechModelPerformanceRatings = ParakeetSpeechModelCatalog.PerformanceRatings

/// Descriptive measurements explain the library's relative product ratings.
/// A background installation scan can replace the default with the imported export's metadata.
nonisolated struct SpeechModelLibraryMetadata: Equatable, Sendable {
    let size: String
    let processor: String
    let recommendedMemory: String
    let features: String
    let performanceRatings: SpeechModelPerformanceRatings
    let performanceExplanation: String
    let cardDescription: String?
    let hardwareLabel: String?

    init(size: String, processor: String, recommendedMemory: String, features: String,
         performanceRatings: SpeechModelPerformanceRatings, performanceExplanation: String,
         cardDescription: String? = nil, hardwareLabel: String? = nil) {
        self.size = size
        self.processor = processor
        self.recommendedMemory = recommendedMemory
        self.features = features
        self.performanceRatings = performanceRatings
        self.performanceExplanation = performanceExplanation
        self.cardDescription = cardDescription
        self.hardwareLabel = hardwareLabel
    }
}
