import Foundation

nonisolated extension ParakeetSpeechModelCatalog.Descriptor {
    var supportsWeightUpdates: Bool { self.variant == .mini || self.variant == .pico }
}
