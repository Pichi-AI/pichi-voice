import Foundation

/// Optional live-input capability of the existing per-epoch diarizer. One owner sends every
/// sample, including silence, in order. Calls are joined and serial; a gap is never padded or
/// hidden. The owner must acknowledge activity only after all consumers release that prefix.
nonisolated protocol MeetingIncrementalNemotronDiarizerSession: MeetingNemotronDiarizerSession {
    /// Every nonfinal prefix through this absolute sample count has a zero processed
    /// watermark and no activity, regardless of how the input was partitioned.
    var initialUnscoredSamples: Int { get }
    func appendStreaming(_ samples: [Float], sourceStartSample: Int) async throws -> MeetingIncrementalDiarizationUpdate
    func finishStreaming(totalSamples: Int) async throws -> MeetingIncrementalDiarizationUpdate
    func discardActivity(beforeSample: Int) async throws
    /// Joins an admitted native call before releasing model state. No further input is valid.
    func cleanupStreaming() async
}

extension MeetingIncrementalNemotronDiarizerSession {
    nonisolated var initialUnscoredSamples: Int { 0 }
}

/// Activity is a non-destructive snapshot, not a delta. Open voices retain their real start
/// internally and are clipped to this retained window in the snapshot. The watermark covers
/// emitted 10 ms output only, excluding the model's still-buffered right context.
nonisolated struct MeetingIncrementalDiarizationUpdate: Equatable, Sendable {
    let activity: [MeetingNemotronSpeakerSegment]
    let acceptedThroughSample: Int
    let processedThroughSample: Int
    let retainedFromSample: Int
    let isFinal: Bool

    /// Validate the native clock and all intervals before projecting a later acknowledgement.
    func validate(after previous: Self, accepted: Int, retainedFrom: Int, final: Bool) throws {
        guard self.acceptedThroughSample == accepted,
              self.acceptedThroughSample >= previous.acceptedThroughSample,
              self.processedThroughSample >= previous.processedThroughSample,
              self.processedThroughSample <= self.acceptedThroughSample,
              self.retainedFromSample == retainedFrom,
              self.retainedFromSample <= self.processedThroughSample,
              self.isFinal == final, !final || self.processedThroughSample == self.acceptedThroughSample,
              self.activity.count <= 16_384,
              self.activity.allSatisfy({ (0..<8).contains($0.slotIndex) && $0.start.isFinite && $0.end.isFinite
                  && $0.start >= Double(self.retainedFromSample) / 16_000 && $0.end > $0.start
                  && $0.end <= Double(self.processedThroughSample) / 16_000 + 0.000_001 }) else {
            throw MeetingIncrementalDiarizationError.invalidWatermark
        }
    }
}

nonisolated enum MeetingIncrementalDiarizationError: Error, Equatable {
    case invalidInput
    case nonContiguousInput
    case alreadyFinished
    case concurrentOperation
    case closed
    case activityCapacityExceeded
    case invalidWatermark
}

/// Exact source/output clocks shared by native input and model-free contract checks. No audio,
/// probabilities, model selection or persistence belongs here.
nonisolated struct MeetingIncrementalDiarizationClock {
    private(set) var acceptedThroughSample = 0
    private(set) var processedThroughSample = 0
    private(set) var retainedFromSample = 0
    private(set) var isFinal = false

    func validateAppend(sampleCount: Int, sourceStartSample: Int) throws {
        guard !self.isFinal else { throw MeetingIncrementalDiarizationError.alreadyFinished }
        guard sampleCount > 0, sampleCount <= 320_000,
              sampleCount <= Int.max - self.acceptedThroughSample else {
            throw MeetingIncrementalDiarizationError.invalidInput
        }
        guard sourceStartSample == self.acceptedThroughSample else {
            throw MeetingIncrementalDiarizationError.nonContiguousInput
        }
    }

    mutating func accept(sampleCount: Int, sourceStartSample: Int, outputFrameCount: Int) throws {
        try self.validateAppend(sampleCount: sampleCount, sourceStartSample: sourceStartSample)
        let accepted = self.acceptedThroughSample + sampleCount
        let processed = try Self.outputSample(outputFrameCount, accepted: accepted)
        guard processed >= self.processedThroughSample else { throw MeetingIncrementalDiarizationError.invalidWatermark }
        self.acceptedThroughSample = accepted
        self.processedThroughSample = processed
    }

    func validateFinish(totalSamples: Int) throws {
        guard !self.isFinal else { throw MeetingIncrementalDiarizationError.alreadyFinished }
        guard totalSamples == self.acceptedThroughSample else { throw MeetingIncrementalDiarizationError.nonContiguousInput }
    }

    mutating func finish(totalSamples: Int, outputFrameCount: Int) throws {
        try self.validateFinish(totalSamples: totalSamples)
        let processed = try Self.outputSample(outputFrameCount, accepted: totalSamples)
        guard processed == totalSamples else { throw MeetingIncrementalDiarizationError.invalidWatermark }
        self.processedThroughSample = processed
        self.isFinal = true
    }

    mutating func discard(beforeSample: Int) throws {
        guard beforeSample >= self.retainedFromSample, beforeSample <= self.processedThroughSample else {
            throw MeetingIncrementalDiarizationError.invalidWatermark
        }
        self.retainedFromSample = beforeSample
    }

    private static func outputSample(_ frameCount: Int, accepted: Int) throws -> Int {
        // The native frontend centers a 400-sample window in a 512-sample FFT. Its final
        // frame count is 1 + floor((N + 112) / 160), so an arbitrary Stop can emit TWO
        // extra frames when N % 160 >= 48. Integer decomposition avoids N + 112 overflow.
        // Keep the same exact frontend bound and clip padding out of acoustic coverage.
        let maximumFrames = accepted / 160 + 1 + (accepted % 160 + 112) / 160
        guard frameCount >= 0, frameCount <= Int.max / 160,
              frameCount <= maximumFrames else { throw MeetingIncrementalDiarizationError.invalidWatermark }
        return min(accepted, frameCount * 160)
    }
}

/// Streaming recognition without speaker labels keeps the same pipeline and needs a participant
/// that only keeps the clocks: every sample is scored at once and no voice is ever reported. It
/// opens no model, keeps no audio and never produces an identity.
actor MeetingSpeakerFreeDiarizerSession: MeetingIncrementalNemotronDiarizerSession {
    private var clock = MeetingIncrementalDiarizationClock()
    private var closed = false

    func diarize(samples _: [Float]) async throws -> [MeetingNemotronSpeakerSegment] { [] }

    func appendStreaming(_ samples: [Float], sourceStartSample: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        try self.requireOpen()
        try self.clock.accept(sampleCount: samples.count, sourceStartSample: sourceStartSample,
            outputFrameCount: Self.frames(covering: self.clock.acceptedThroughSample + samples.count))
        return self.update()
    }

    func finishStreaming(totalSamples: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        try self.requireOpen()
        try self.clock.finish(totalSamples: totalSamples,
            outputFrameCount: Self.frames(covering: self.clock.acceptedThroughSample))
        return self.update()
    }

    func discardActivity(beforeSample: Int) async throws {
        guard !self.closed else { throw MeetingIncrementalDiarizationError.closed }
        try self.clock.discard(beforeSample: beforeSample)
    }

    func cleanupStreaming() async { self.closed = true }

    private func requireOpen() throws {
        try Task.checkCancellation()
        guard !self.closed else { throw MeetingIncrementalDiarizationError.closed }
    }

    /// Output frames that score every sample at once; the clock clips the last one.
    private static func frames(covering samples: Int) -> Int { (samples + 159) / 160 }

    private func update() -> MeetingIncrementalDiarizationUpdate {
        .init(activity: [], acceptedThroughSample: self.clock.acceptedThroughSample,
              processedThroughSample: self.clock.processedThroughSample,
              retainedFromSample: self.clock.retainedFromSample, isFinal: self.clock.isFinal)
    }
}

nonisolated struct MeetingSpeakerFreeDiarizerFactory: MeetingNemotronDiarizerFactory {
    func makeDiarizer(epoch _: MeetingAnalysisEpochID) async throws -> any MeetingNemotronDiarizerSession {
        try Task.checkCancellation()
        return MeetingSpeakerFreeDiarizerSession()
    }
}
