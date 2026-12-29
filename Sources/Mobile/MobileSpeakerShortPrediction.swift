#if arch(arm64)
@preconcurrency import CoreML
import Foundation

/// Attempt-local first windows only. This route receives the same three arrays
/// as the standard model, after frontend and before the one streaming updater.
final nonisolated class MobileSpeakerShortPrediction {
    private var slot: MobileSpeakerPreparation.Slot?
    private var graph: MobileSpeakerPreparation.Graph?
    private let positions: MLMultiArray

    init(slot: MobileSpeakerPreparation.Slot) throws {
        self.slot = slot
        self.positions = try MLMultiArray(shape: [NSNumber(value: MobileSpeakerShortLayout.rows)], dataType: .int32)
    }

    /// Logical rows are packed from the populated prefixes of the fixed inputs.
    /// The sentinel indexes the graph's zero row. Keep guard rows for the final convolution.
    static func indices(config: Nemotron3Config, cache: Int, fifo: Int, mel: Int) -> [Int32] {
        guard !config.splitGraph, config.chunkLen == 128, config.chunkLeftContext == 0,
              config.chunkRightContext == 4, config.spkcacheLen == 264, config.fifoLen == 40,
              config.spkcacheUpdatePeriod == Nemotron3Config.fast128.spkcacheUpdatePeriod,
              (0...264).contains(cache), (0...40).contains(fifo), (1...1056).contains(mel) else { return [] }
        let encoded = (mel + 7) / 8
        let count = cache + fifo + encoded
        guard count <= MobileSpeakerShortLayout.activeLimit else { return [] }
        var rows = [Int32]()
        rows.reserveCapacity(MobileSpeakerShortLayout.rows)
        rows.append(contentsOf: (0..<Int32(cache)))
        rows.append(contentsOf: (264..<(264 + Int32(fifo))))
        rows.append(contentsOf: (304..<(304 + Int32(encoded))))
        rows.append(contentsOf: repeatElement(436, count: MobileSpeakerShortLayout.rows - count))
        return rows
    }

    static func read(_ output: MLFeatureProvider, name: String, frames: Int, channels: Int, padTo: Int) throws -> [Float] {
        guard let array = output.featureValue(for: name)?.multiArrayValue,
              array.shape.map(\.intValue) == [1, frames, channels],
              array.dataType == .float16 || array.dataType == .float32,
              frames > 0, padTo >= frames, padTo <= 436 * 8, (1...512).contains(channels)
        else { throw MobileSpeakerShortLayout.Failure.invalidLayout }
        var values = Nemotron3Models.floats(from: array)
        let bounded = name != "chunk_pre_encode_embs"
        guard values.count == frames * channels,
              values.allSatisfy({ $0.isFinite && (!bounded || (0...1).contains($0)) }) else {
            throw MobileSpeakerShortLayout.Failure.invalidLayout
        }
        values.append(contentsOf: repeatElement(0, count: (padTo - frames) * channels))
        return values
    }

    func run(
        config: Nemotron3Config, state: Nemotron3StreamingState, mel: Int,
        input: (chunk: MLMultiArray, cache: MLMultiArray, fifo: MLMultiArray), start: TimeInterval, detailed: Bool
    ) throws -> Nemotron3Models.Output? {
        if let slot {
            self.graph = slot.take()
            self.slot = nil
        }
        guard let graph else { return nil }
        let rows = Self.indices(config: config, cache: state.spkcacheLength, fifo: state.fifoLength, mel: mel)
        guard !rows.isEmpty else {
            self.graph = nil
            return nil
        }
        do {
            try Task.checkCancellation()
            for (i, index) in rows.enumerated() { self.positions[i] = NSNumber(value: index) }
            let inputs = try MLDictionaryFeatureProvider(dictionary: [
                "chunk": MLFeatureValue(multiArray: input.chunk),
                "spkcache": MLFeatureValue(multiArray: input.cache),
                "fifo": MLFeatureValue(multiArray: input.fifo),
                "positions": MLFeatureValue(multiArray: self.positions)
            ])
            let clock = ProcessInfo.processInfo
            let began = clock.systemUptime
            let result = try graph.model.prediction(from: inputs)
            let end = clock.systemUptime
            try Task.checkCancellation()
            let size = MobileSpeakerShortLayout.rows
            let low = try Self.read(result, name: "speaker_preds", frames: size, channels: 8, padTo: 436)
            let high = try Self.read(result, name: "speaker_preds_10ms", frames: size * 8, channels: 8, padTo: 436 * 8)
            let projection = try Self.read(result, name: "chunk_pre_encode_embs", frames: 132, channels: 512, padTo: 132)
            try Task.checkCancellation()
            if detailed { MeetingTimelineTrace.shared?.record("diarizer_short_prediction", fields: ["rows": String(size)]) }
            return .init(
                predictions: low,
                highResPredictions: high,
                chunkEmbeddings: projection,
                chunkLength: (mel + 7) / 8,
                inputPrepSeconds: began - start,
                predictSeconds: end - began,
                readbackSeconds: clock.systemUptime - end,
                projectionSeconds: 0,
                packingSeconds: detailed ? began - start : 0,
                firstPredictionSeconds: detailed ? end - began : 0,
                retryPredictionSeconds: 0,
                backingFallbackCount: 0
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            // No updater has run. Fall through to the original graph on the same
            // inputs without feeding audio or advancing the speaker cache twice.
            self.graph = nil
            DebugLogger.shared.info("streaming_short_layout=fallback", source: "MeetingPCMRuntime")
            return nil
        }
    }
}
#endif
