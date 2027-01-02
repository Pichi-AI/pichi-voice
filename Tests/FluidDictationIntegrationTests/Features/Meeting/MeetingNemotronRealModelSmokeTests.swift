import AVFoundation
import CoreML
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Stage E of `MEETING_TRANSCRIPTION_IMPLEMENTATION_PLAN.md`: opt-in smoke test of the real
/// Nemotron path — the supplied mlpackage, the production runtime's diarization phase, real audio.
/// Real models require explicit opt-in. CI checks the terminal flush using synthetic model
/// outputs to verify call counts and speaker intervals without downloading weights.
@MainActor
final class MeetingNemotronRealModelSmokeTests: XCTestCase {
    private func writeSmokeWAV(into directory: URL, seconds: Double = 6.0) throws -> (url: URL, samples: [Float]) {
        let sampleRate: Double = 16_000
        let frameCount = AVAudioFrameCount((seconds * sampleRate).rounded())
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false
        // Fixed test fixture: missing required audio storage or evidence is a setup failure.
        // swiftlint:disable:next force_unwrapping
        )!
        // Fixed test fixture: missing required audio storage or evidence is a setup failure.
        // swiftlint:disable:next force_unwrapping
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
        buffer.frameLength = frameCount
        // Fixed test fixture: missing required audio storage or evidence is a setup failure.
        // swiftlint:disable:next force_unwrapping
        let data = buffer.floatChannelData![0]
        // Two voiced bursts of different pitches separated by silence: structure only, not speech.
        for frame in 0..<Int(frameCount) {
            let t = Double(frame) / sampleRate
            let inFirstBurst = t >= 0.5 && t < 2.5
            let inSecondBurst = t >= 3.5 && t < 5.5
            let frequency: Float = inFirstBurst ? 180 : (inSecondBurst ? 320 : 0)
            data[frame] = frequency > 0
                ? 0.4 * sin(2 * Float.pi * frequency * Float(frame) / 16_000)
                : 0
        }
        let url = directory.appendingPathComponent("smoke.wav")
        do {
            let file = try AVAudioFile(
                forWriting: url,
                settings: format.settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try file.write(from: buffer)
        }
        let samples = Array(UnsafeBufferPointer(start: data, count: Int(frameCount)))
        return (url, samples)
    }

    /// Opt-in parity probe: runs the production diarizer on real recordings and writes every
    /// segment to JSON, so the app can be compared with NVIDIA's NeMo reference on the same audio.
    /// Set FLUIDVOICE_NEMOTRON_PARITY_AUDIO (comma-separated 16 kHz mono WAVs),
    /// FLUIDVOICE_NEMOTRON_PARITY_MODEL (.mlpackage) and FLUIDVOICE_NEMOTRON_PARITY_OUT (JSON path).
    /// Set FLUIDVOICE_NEMOTRON_PARITY_BOUNDED_REPLAY=1 to probe stopped-recording replay.
    func testProductionDiarizerSegmentsForParity() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let audioList = environment["FLUIDVOICE_NEMOTRON_PARITY_AUDIO"],
              let modelPath = environment["FLUIDVOICE_NEMOTRON_PARITY_MODEL"],
              let outputPath = environment["FLUIDVOICE_NEMOTRON_PARITY_OUT"]
        else {
            throw XCTSkip("set the FLUIDVOICE_NEMOTRON_PARITY_* variables to run the parity probe")
        }
        #if arch(arm64)
        let locator = MeetingNemotronModelLocator(injectedURL: URL(fileURLWithPath: modelPath))
        let runtime = MeetingParakeetNemotronRuntime(asrServiceProvider: { ASRService() }, modelLocator: locator)
        let audioURLs = audioList.split(separator: ",").map { URL(fileURLWithPath: String($0)) }
        var report: [String: [[Double]]] = [:]
        let boundedReplay = environment["FLUIDVOICE_NEMOTRON_PARITY_BOUNDED_REPLAY"] == "1"
        _ = try await runtime.withNemotronDiarization(artifact: try locator.locate()) { factory in
            for url in audioURLs {
                let file = try AVAudioFile(forReading: url)
                XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
                XCTAssertEqual(file.processingFormat.channelCount, 1)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat,
                    frameCapacity: AVAudioFrameCount(file.length)
                ))
                try file.read(into: buffer)
                let channel = try XCTUnwrap(buffer.floatChannelData?[0])
                let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
                let epoch = MeetingAnalysisEpochID(trackID: UUID(), ordinal: 0)
                let diarizer = try await factory.makeDiarizer(epoch: epoch)
                let segments: [MeetingNemotronSpeakerSegment]
                if boundedReplay {
                    segments = try await diarizer.diarize(source: ParityReplaySource(samples: samples))
                } else {
                    segments = try await diarizer.diarize(samples: samples)
                }
                report[url.lastPathComponent] = segments.map { [Double($0.slotIndex), $0.start, $0.end] }
            }
            return MeetingNemotronPhaseResult()
        }
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: outputPath))
        #else
        throw XCTSkip("the production runtime is Apple-Silicon only")
        #endif
    }

    private nonisolated struct ParityReplaySource: MeetingPCMReplaySource {
        let samples: [Float]
        var totalSampleCount: Int { samples.count }
        func readSamples(in range: Range<Int>) async throws -> [Float] { Array(samples[range]) }
    }

    #if arch(arm64)
    /// Record actual native invocations, with one synthetic active speaker and no model file.
    private nonisolated final class TailModel: MLModel, @unchecked Sendable {
        private let lock = NSLock()
        private var predictions = 0
        var calls: Int { lock.withLock { predictions } }

        override func prediction(from input: MLFeatureProvider, options: MLPredictionOptions) throws -> MLFeatureProvider {
            lock.withLock { predictions += 1 }
            let cache = try XCTUnwrap(input.featureValue(for: "spkcache_lengths")?.multiArrayValue)
            let fifo = try XCTUnwrap(input.featureValue(for: "fifo_lengths")?.multiArrayValue)
            let firstFrame = (cache[0].intValue + fifo[0].intValue) * 8
            for (name, value) in options.outputBackings {
                let array = try XCTUnwrap(value as? MLMultiArray)
                guard array.dataType == .float16 else { throw NSError(domain: "ExpectedFP16Output", code: 1) }
                array.withUnsafeMutableBufferPointer(ofType: Float16.self) { buffer, _ in
                    buffer.update(repeating: 0)
                    if name == "speaker_preds_10ms" {
                        for index in stride(from: 0, to: buffer.count, by: 8) {
                            buffer[index] = 0.875
                            // A quiet slot tags each 10 ms position within this chunk, starting at one.
                            buffer[index + 1] = Float16(max(0, index / 8 - firstFrame + 1)) / 8192
                        }
                    }
                }
            }
            return try MLDictionaryFeatureProvider(dictionary: options.outputBackings)
        }
    }

    func testFast32PartialRightContextStaysOutOfFIFO() throws {
        let config = try XCTUnwrap(Nemotron3Config.preset(named: "fast32-split-w8a8"))
        let updater = Nemotron3StateUpdater(config: config, silenceEmbedding: Array(repeating: 0, count: config.preEncoderDims))
        var state = Nemotron3StreamingState(config: config)
        let embeddings = (1...config.chunkEncFrames).flatMap { repeatElement(Float($0), count: config.preEncoderDims) }
        let result = try updater.update(
            state: &state,
            chunkEmbeddings: embeddings,
            chunkEncLength: 35,
            predictions: Array(repeating: 0, count: config.packedFrames * config.numSpeakers),
            highResPredictions: Array(repeating: 0, count: config.packedFrames * config.upsampleFactor * config.numSpeakers),
            lc: 0,
            rc: 3
        )
        XCTAssertEqual(result.frameCount, 256)
        XCTAssertEqual(state.fifoLength, 32)
        XCTAssertEqual(state.fifo[31 * config.preEncoderDims], 32)
        XCTAssertEqual(state.fifo[32 * config.preEncoderDims], 0)
    }

    func testPartialRightContextKeepsEveryPositionInStreamingBatchAndMaskedBatch() throws {
        let config = Nemotron3Config.fast128
        let models = try Nemotron3Models(
            config: config,
            model: TailModel(),
            silenceEmbedding: Array(repeating: 0.125, count: 512)
        )
        let diarizer = Nemotron3Diarizer(config: config, models: models)
        func positions(_ probabilities: [Float]) -> [Int] {
            stride(from: 1, to: probabilities.count, by: config.numSpeakers).map { Int(probabilities[$0] * 8192) }
        }

        // Bracket the eight affected lengths with the fully covered and full-context cases.
        for tail in 16...25 {
            let frames = 1024 + tail
            let samples = Array(repeating: Float(0.1), count: (frames - 1) * 160)
            diarizer.reset()
            diarizer.appendAudio(samples)
            let chunks = try diarizer.finishStream(discardingSpeakerState: true)
            XCTAssertEqual(chunks.map(\.frameCount), tail == 16 ? [frames] : [1024, tail])
            let streamed = chunks.flatMap(\.probabilities)
            let expected = tail == 16 ? Array(1...frames) : Array(1...1024) + Array(1...tail)
            XCTAssertEqual(positions(streamed), expected)

            let batch = try diarizer.processComplete(samples)
            XCTAssertEqual(batch.frameCount, frames)
            XCTAssertEqual(batch.probabilities, streamed)

            // Silence in the first core must not mask the beginning of the next one.
            let masked = try diarizer.processComplete(samples, speechMask: (0..<frames).map { $0 >= 1024 })
            XCTAssertEqual(positions(masked.probabilities), Array(repeating: 0, count: 1024) + Array(1...tail))
        }
    }

    func testOnlyTheSessionWhoseFirstWindowIsStillOpenCanTakeTheLongTail() async throws {
        let samples = Array(repeating: Float(0.1), count: 148_800)
        let epoch = MeetingAnalysisEpochID(trackID: UUID(), ordinal: 0)
        for config in [Nemotron3Config.fast128, .fast32] {
            let model = TailModel()
            let models = try Nemotron3Models(
                config: config, model: model, silenceEmbedding: Array(repeating: 0.125, count: 512))
            let factory = Fast32NemotronDiarizerFactory(config: config, models: models)
            defer { factory.cleanup() }
            let live = try await factory.makeDiarizer(epoch: epoch)
            let streaming = try XCTUnwrap(live as? any MeetingIncrementalNemotronDiarizerSession)
            let beside = MeetingDiarizerBesideRecognition(streaming)
            let prefix = try await beside.appendStreaming(Array(samples.prefix(48_000)), sourceStartSample: 0)
            let tail = Array(samples.dropFirst(prefix.acceptedThroughSample))
            let offered = await beside.offerFinalTail(tail, sourceStartSample: prefix.acceptedThroughSample)
            XCTAssertEqual(offered, config.chunkLen == 128)
            let pending = try await beside.appendStreaming(tail, sourceStartSample: prefix.acceptedThroughSample)
            if offered {
                XCTAssertEqual(pending.processedThroughSample, 0)
                XCTAssertTrue(pending.activity.isEmpty)
            }
            let update = try await beside.finishStreaming(totalSamples: samples.count)
            XCTAssertEqual(update.processedThroughSample, samples.count)
            XCTAssertEqual(update.activity, [MeetingNemotronSpeakerSegment(slotIndex: 0, start: 0, end: 9.3)])
            XCTAssertEqual(model.calls, config.chunkLen == 128 ? 1 : 4)
            await beside.cleanupStreaming()
        }
    }

    func testTerminalFlushSkipsOnlyEmptyPredictionsInLiveReplayAndRestoredSessions() async throws {
        // At 164800 samples the first prediction already emits all 1031 frames. At 166400
        // the second prediction owns all 17 tail frames. Both end before live warmup.
        for (count, tailFrames, terminalCalls) in [(164_800, 0, 1), (166_400, 17, 2)] {
            let samples = Array(repeating: Float(0.1), count: count)
            let config = Nemotron3Config.fast128
            let model = TailModel()
            let models = try Nemotron3Models(
                config: config, model: model, silenceEmbedding: Array(repeating: 0.125, count: 512))
            let reference = Nemotron3Diarizer(config: config, models: models)
            reference.appendAudio(samples)
            XCTAssertTrue(try reference.processBufferedAudio().isEmpty)
            let checkpoint = try MeetingFast32Checkpoint(
                sourceSampleCount: count,
                sampleCursor: count,
                diarizer: reference.streamingSnapshot(),
                intervals: MeetingFast32SpeakerIntervals()
            ).encode(config: config)
            let chunks = try reference.finishStream()
            XCTAssertEqual(chunks.last?.frameCount, tailFrames)
            XCTAssertEqual(model.calls, 2, "Public stateful finish preserves even a FIFO-only update")
            let expected = [MeetingNemotronSpeakerSegment(slotIndex: 0, start: 0, end: Double(count) / 16_000)]

            let factory = Fast32NemotronDiarizerFactory(config: config, models: models)
            defer { factory.cleanup() }
            let epoch = MeetingAnalysisEpochID(trackID: UUID(), ordinal: 0)
            let live = try await factory.makeDiarizer(epoch: epoch)
            let streaming = try XCTUnwrap(live as? any MeetingIncrementalNemotronDiarizerSession)
            _ = try await streaming.appendStreaming(samples, sourceStartSample: 0)
            let update = try await streaming.finishStreaming(totalSamples: count)
            XCTAssertEqual(update.processedThroughSample, count)
            XCTAssertEqual(update.activity, expected)
            XCTAssertEqual(model.calls, 2 + terminalCalls)

            let replay = try await factory.makeDiarizer(epoch: epoch)
            let segments = try await replay.diarize(samples: samples)
            XCTAssertEqual(segments, expected)
            XCTAssertEqual(model.calls, 2 + 2 * terminalCalls)
            let resumable = try XCTUnwrap(replay as? any MeetingResumableNemotronDiarizerSession)
            let restored = try await resumable.diarize(source: ParityReplaySource(samples: samples), restoring: checkpoint) { _ in
                XCTFail("Restoring the last pre-padding checkpoint should only flush")
            }
            XCTAssertEqual(restored, expected)
            XCTAssertEqual(model.calls, 2 + 3 * terminalCalls)
        }
    }
    #endif

    /// Opt-in threshold probe for the cross-epoch voice matcher: cuts each recording where the app
    /// cut it, diarizes every piece with fresh state, and writes each slot's voice embeddings.
    /// FLUIDVOICE_VOICE_PROBE_SPEC is a JSON list of {"audio": path, "cuts": [seconds]};
    /// FLUIDVOICE_NEMOTRON_PARITY_MODEL is the .mlpackage; FLUIDVOICE_VOICE_PROBE_OUT is the output.
    func testVoiceProfilesAcrossEpochsForThresholdProbe() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let specPath = environment["FLUIDVOICE_VOICE_PROBE_SPEC"],
              let modelPath = environment["FLUIDVOICE_NEMOTRON_PARITY_MODEL"],
              let outputPath = environment["FLUIDVOICE_VOICE_PROBE_OUT"]
        else {
            throw XCTSkip("set the FLUIDVOICE_VOICE_PROBE_* variables to run the voice probe")
        }
        #if arch(arm64)
        struct Track: Decodable {
            let audio: String
            let cuts: [Double]
        }
        let tracks = try JSONDecoder().decode([Track].self, from: Data(contentsOf: URL(fileURLWithPath: specPath)))
        let locator = MeetingNemotronModelLocator(injectedURL: URL(fileURLWithPath: modelPath))
        let runtime = MeetingParakeetNemotronRuntime(asrServiceProvider: { ASRService() }, modelLocator: locator)
        var report: [[String: Any]] = []
        for track in tracks {
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: track.audio))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(
                pcmFormat: file.processingFormat,
                frameCapacity: AVAudioFrameCount(file.length)
            ))
            try file.read(into: buffer)
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            let bounds = [0] + track.cuts.map { Int($0 * 16_000) } + [samples.count]
            let trackID = UUID()
            let phase = try await runtime.withNemotronDiarization(artifact: try locator.locate()) { factory in
                var result = MeetingNemotronPhaseResult()
                for piece in 0..<(bounds.count - 1) {
                    let epoch = MeetingAnalysisEpochID(trackID: trackID, ordinal: piece)
                    let pieceSamples = Array(samples[bounds[piece]..<bounds[piece + 1]])
                    let segments = try await factory.makeDiarizer(epoch: epoch).diarize(samples: pieceSamples)
                    result.voiceSamples += MeetingSpeakerVoiceSamples.collect(
                        epoch: epoch, samples: pieceSamples, segments: segments
                    )
                    let offset = Double(bounds[piece]) / 16_000
                    result.activity += segments.map {
                        MeetingBackendSpeakerActivity(
                            token: MeetingBackendSpeakerToken(analysisEpochID: epoch, label: "slot-\($0.slotIndex)"),
                            start: $0.start + offset,
                            end: $0.end + offset
                        )
                    }
                }
                return result
            }
            let profiles = try await runtime.speakerVoiceProfiles(samples: phase.voiceSamples)
            report.append([
                "audio": track.audio,
                "activity": phase.activity.map {
                    ["piece": $0.token.analysisEpochID.ordinal, "label": $0.token.label, "start": $0.start, "end": $0.end]
                },
                "profiles": profiles.map {
                    ["piece": $0.token.analysisEpochID.ordinal, "label": $0.token.label, "embeddings": $0.embeddings]
                },
            ])
        }
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        try data.write(to: URL(fileURLWithPath: outputPath))
        #else
        throw XCTSkip("the production runtime is Apple-Silicon only")
        #endif
    }

    func testRealNemotronModelDiarizesWithFreshStatePerEpoch() async throws {
        guard ProcessInfo.processInfo.environment["FLUIDVOICE_NEMOTRON_SMOKE_TEST"] == "1" else {
            throw XCTSkip("set FLUIDVOICE_NEMOTRON_SMOKE_TEST=1 to run the real-model smoke test")
        }
        let environment = ProcessInfo.processInfo.environment
        let modelURL: URL
        if let override = environment[MeetingNemotronModelLocator.environmentOverrideKey],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            modelURL = URL(fileURLWithPath: override)
        } else {
            modelURL = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // FluidDictationIntegrationTests
                .deletingLastPathComponent() // Tests
                .deletingLastPathComponent() // repo root
                .appendingPathComponent("nemotron-3-diarization/models/nemotron_diar_fp16.mlpackage")
        }
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw XCTSkip("no Nemotron model package at \(modelURL.path)")
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("nemotron-smoke-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let (_, samples) = try self.writeSmokeWAV(into: directory)

        #if arch(arm64)
        let runtime = MeetingParakeetNemotronRuntime(
            asrServiceProvider: { ASRService() },
            modelLocator: MeetingNemotronModelLocator(
                injectedURL: modelURL,
                environment: environment
            )
        )
        let trackID = UUID()
        let epoch0 = MeetingAnalysisEpochID(trackID: trackID, ordinal: 0)
        let epoch1 = MeetingAnalysisEpochID(trackID: trackID, ordinal: 1)
        let duration = Double(samples.count) / 16_000

        let artifact = try MeetingNemotronModelLocator(
            injectedURL: modelURL,
            environment: environment
        ).locate()
        let results = try await runtime.withNemotronDiarization(artifact: artifact) { factory in
            var collected = MeetingNemotronPhaseResult()
            for epoch in [epoch0, epoch1] {
                let diarizer = try await factory.makeDiarizer(epoch: epoch)
                let segments = try await diarizer.diarize(samples: samples)
                // Test-only completion marker; the runtime phase result has no separate
                // success ledger for a valid epoch that happens to contain no speech.
                collected.failures[epoch] = "smokeCompleted"
                collected.activity.append(contentsOf: segments.map {
                    MeetingBackendSpeakerActivity(
                        token: MeetingBackendSpeakerToken(
                            analysisEpochID: epoch,
                            label: "slot-\($0.slotIndex)"
                        ),
                        start: $0.start,
                        end: $0.end
                    )
                })
            }
            return collected
        }

        XCTAssertEqual(Set(results.failures.keys), [epoch0, epoch1])
        for segment in results.activity {
            XCTAssertGreaterThanOrEqual(segment.start, 0, "\(segment.token.analysisEpochID)")
            XCTAssertGreaterThan(segment.end, segment.start, "\(segment.token.analysisEpochID)")
            XCTAssertLessThanOrEqual(
                segment.end,
                duration + 0.5,
                "\(segment.token.analysisEpochID): segments stay inside the audio"
            )
        }
        #else
        throw XCTSkip("the production runtime is Apple-Silicon only")
        #endif
    }
}
