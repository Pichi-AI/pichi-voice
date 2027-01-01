@preconcurrency import AVFoundation
import CoreMedia
import Foundation

/// True requires complete, measured non-speech coverage on the original capture clock.
/// Missing, stale or uncertain activity evidence must return false and preserve recognition.
typealias MeetingConfidentNonSpeechQuery = @Sendable (TimeInterval, TimeInterval) async -> Bool

extension MeetingProcessingPipeline {
    /// PCM input is another input capability of the existing pipeline, not another meeting
    /// coordinator or model installer. Selection, residency, canonical assembly and storage are
    /// owned by the injected operations that the pipeline freezes before capture starts.
    nonisolated static func makeMemoryAudioConsumer(
        chunkSeconds: Double = 12,
        maximumPendingSeconds: Double = 60,
        maximumShedSeconds: Double = MeetingLiveAudioShedMeter.defaultMaximumEpisodeSeconds,
        initialChunkSeconds: Double? = nil,
        sourceTimeline: MeetingPCMSourceTimeline? = nil,
        recognize: @escaping @Sendable ([Float], TimeInterval) async throws -> MeetingPCMTranscriptBatch,
        checkpoint: @escaping @Sendable (MeetingPCMTranscriptBatch) async throws -> Void,
        didProcessWindow: (@Sendable (MeetingPCMWindowProcessingFeedback) async throws -> Void)? = nil,
        finalize: (@Sendable () async throws -> MeetingPCMTranscriptBatch?)? = nil,
        diagnostic: @escaping @Sendable (String) -> Void = { DebugLogger.shared.info($0, source: "MeetingMemoryAudio") },
        liveCoverageLost: (@Sendable () -> Void)? = nil,
        failure: @escaping @Sendable (Error) -> Void
    ) throws -> any MeetingMemoryAudioConsuming {
        try MeetingPipelineMemoryAudioConsumer(chunkSeconds: chunkSeconds,
                                              maximumPendingSeconds: maximumPendingSeconds,
                                              maximumShedSeconds: maximumShedSeconds,
                                              initialChunkSeconds: initialChunkSeconds,
                                              sourceTimeline: sourceTimeline,
                                              recognition: .sealed(recognize), checkpoint: checkpoint, didProcessWindow: didProcessWindow,
                                              finalize: finalize, diagnostic: diagnostic,
                                              liveCoverageLost: liveCoverageLost, failure: failure)
    }

    /// The same bounded transport can start one recognizer while an attribution window is
    /// still growing. The recognizer owns its accumulator and joins each inference before
    /// appending the next delta. Frames leave the pending budget after inference releases PCM;
    /// the sole worker still joins the durable checkpoint before starting the next window.
    nonisolated static func makeProgressiveMemoryAudioConsumer(
        chunkSeconds: Double = 12,
        maximumPendingSeconds: Double = 60,
        maximumShedSeconds: Double = MeetingLiveAudioShedMeter.defaultMaximumEpisodeSeconds,
        initialPreviewSeconds: Double = 3,
        previewIntervalSeconds: Double = 3,
        confidentlyNonSpeech: MeetingConfidentNonSpeechQuery? = nil,
        endActivityInput: (@Sendable () -> Void)? = nil,
        pauseEndpointSilenceSeconds: Double? = nil,
        idleBoundarySeconds: Double? = nil,
        sourceTimeline: MeetingPCMSourceTimeline? = nil,
        recognize: @escaping @Sendable (MeetingPCMProgressiveWindow, TimeInterval) async throws -> MeetingPCMTranscriptBatch,
        checkpoint: @escaping @Sendable (MeetingPCMTranscriptBatch) async throws -> Void,
        didProcessWindow: (@Sendable (MeetingPCMWindowProcessingFeedback) async throws -> Void)? = nil,
        finalize: (@Sendable () async throws -> MeetingPCMTranscriptBatch?)? = nil,
        diagnostic: @escaping @Sendable (String) -> Void = { DebugLogger.shared.info($0, source: "MeetingMemoryAudio") },
        liveCoverageLost: (@Sendable () -> Void)? = nil,
        failure: @escaping @Sendable (Error) -> Void
    ) throws -> any MeetingMemoryAudioConsuming {
        try MeetingPipelineMemoryAudioConsumer(chunkSeconds: chunkSeconds,
                                              maximumPendingSeconds: maximumPendingSeconds,
                                              maximumShedSeconds: maximumShedSeconds,
                                              initialChunkSeconds: initialPreviewSeconds,
                                              confidentlyNonSpeech: confidentlyNonSpeech,
                                              endActivityInput: endActivityInput,
                                              pauseEndpointSilenceSeconds: pauseEndpointSilenceSeconds,
                                              idleBoundarySeconds: idleBoundarySeconds,
                                              sourceTimeline: sourceTimeline,
                                              recognition: .progressive(intervalSeconds: previewIntervalSeconds, recognize),
                                              checkpoint: checkpoint, didProcessWindow: didProcessWindow,
                                              finalize: finalize, diagnostic: diagnostic,
                                              liveCoverageLost: liveCoverageLost, failure: failure)
    }

}

nonisolated enum MeetingMemoryAudioError: LocalizedError, Equatable {
    case invalidBudget
    case invalidPCM
    case overload
    case timelineDiscontinuity

    var errorDescription: String? {
        switch self {
        case .invalidBudget: return AppLocalization.text("The in-memory audio budget is invalid.")
        case .invalidPCM: return AppLocalization.text("In-memory transcription requires finite mono 16 kHz PCM.")
        case .overload: return AppLocalization.text("In-memory transcription could not keep up. Recording stopped and completed text was preserved.")
        case .timelineDiscontinuity: return AppLocalization.text("The in-memory microphone timeline changed. Completed text was preserved.")
        }
    }
}

/// Scalar scheduling feedback after protected checkpoint/projection has joined. The transport
/// has released this window's PCM. The remaining charged count describes its admission budget,
/// never elapsed waiting age or capture-to-visible latency.
nonisolated struct MeetingPCMWindowProcessingFeedback: Sendable {
    let sourceStartSample: Int
    let sourceFrameCount: Int
    let chargedPendingFrames: Int
    let maximumPendingFrames: Int
}

/// Ownership of the delta moves to the single worker. `totalFrames` describes the growing
/// window, not the delta length. A final empty delta seals a previously delivered prefix.
nonisolated struct MeetingPCMWindowUpdate: Sendable {
    /// The sole worker clears the transferred delta after appending it, before
    /// awaiting inference. This prevents retaining both delta and accumulator.
    var samples: [Float]
    let totalFrames: Int
    let isFinal: Bool
    /// Only finish() seals the recording. A pause, clock discontinuity or full window
    /// may still need to publish an interim draft while capture continues.
    let endsRecording: Bool
    /// Present only when complete measured quiet coverage sealed this exact delivered prefix.
    /// Stop and fixed-size boundaries do not establish speech endpoint evidence.
    let speechBoundarySample: Int?
}

/// A single growing PCM window, used only underneath the existing memory transport. It holds
/// newly accepted deltas while inference owns an immutable prefix. `next` coalesces every
/// available delta and transfers its array storage; it never copies the full prior prefix.
nonisolated final class MeetingPCMProgressiveWindow: @unchecked Sendable {
    private let lock = NSLock()
    private let initialFrames: Int
    private let intervalFrames: Int
    private let nonSpeechQuery: MeetingConfidentNonSpeechQuery?
    private let pauseEndpointSilenceFrames: Int?
    private let sealAtSpeechBoundary: (@Sendable (MeetingPCMProgressiveWindow, Int, TimeInterval) -> Bool)?
    private var pending: [Float] = []
    private var acceptedFrames = 0
    private var deliveredFrames = 0
    private var deliveredAny = false
    private var sealed = false
    private var endsRecording = false
    private var deliveredFinal = false
    private var speechBoundarySample: Int?
    static let successorFrames = 16_000
    typealias OfferHandler = @Sendable ([Float], Int) async -> Void
    private var finalTailHandler: OfferHandler?
    private var successorHandler: OfferHandler?
    private var terminalError: Error?
    private var waiter: CheckedContinuation<MeetingPCMWindowUpdate?, Error>?

    fileprivate init(initialFrames: Int, intervalFrames: Int,
                     confidentlyNonSpeech: MeetingConfidentNonSpeechQuery? = nil,
                     pauseEndpointSilenceFrames: Int? = nil,
                     pending: [Float] = [],
                     sealAtSpeechBoundary: (@Sendable (MeetingPCMProgressiveWindow, Int, TimeInterval) -> Bool)? = nil) {
        self.initialFrames = initialFrames
        self.intervalFrames = intervalFrames
        self.nonSpeechQuery = confidentlyNonSpeech
        self.pauseEndpointSilenceFrames = pauseEndpointSilenceFrames
        self.sealAtSpeechBoundary = sealAtSpeechBoundary
        self.pending = pending
        self.acceptedFrames = pending.count
    }

    func confidentlyNonSpeech(start: TimeInterval, end: TimeInterval) async -> Bool {
        guard !Task.isCancelled, start.isFinite, end.isFinite, start >= 0, end > start else { return false }
        guard self.lock.withLock({ self.terminalError == nil }) else { return false }
        guard let nonSpeechQuery else { return false }
        let result = await nonSpeechQuery(start, end)
        return !Task.isCancelled && self.lock.withLock({ self.terminalError == nil }) && result
    }

    var usesPauseEndpoint: Bool { self.pauseEndpointSilenceFrames != nil }

    func setFinalTailHandler(_ handler: OfferHandler?) {
        self.lock.withLock { self.finalTailHandler = handler }
    }

    func setSuccessorHandler(_ handler: OfferHandler?) {
        self.lock.withLock { self.successorHandler = handler }
    }

    /// The consumer holds its transport lock. The successor has no reader yet,
    /// so its first slice will also be the first ordinary delivery to the model.
    fileprivate func successorOffer(from successor: MeetingPCMProgressiveWindow, start: Int) -> (@Sendable () async -> Void)? {
        let handler = self.lock.withLock {
            self.terminalError == nil && self.deliveredFinal && !self.endsRecording
                && self.speechBoundarySample == nil ? self.successorHandler : nil
        }
        guard let handler else { return nil }
        let pending = successor.lock.withLock { successor.pending }
        guard pending.count >= Self.successorFrames else { return nil }
        return {
            let prefix = pending.count == Self.successorFrames ? pending : Array(pending.prefix(Self.successorFrames))
            await handler(prefix, start)
        }
    }

    /// Called under the transport lock. If next() has already taken the EOF delta,
    /// ordinary delivery wins. Otherwise share its storage and leave it charged.
    func finalTailOffer(windowStart: Int, end: Int) -> (@Sendable () async -> Void)? {
        self.lock.withLock { () -> (@Sendable () async -> Void)? in
            guard self.terminalError == nil, self.sealed, self.endsRecording, self.speechBoundarySample == nil,
                  self.deliveredAny, !self.deliveredFinal, self.waiter == nil, let handler = self.finalTailHandler,
                  !self.pending.isEmpty, self.acceptedFrames - self.deliveredFrames == self.pending.count,
                  windowStart >= 0, end >= windowStart, end - windowStart == self.acceptedFrames else { return nil }
            let samples = self.pending
            let start = windowStart + self.deliveredFrames
            return { await handler(samples, start) }
        }
    }

    /// Called under the transport lock. Share the sealed array without consuming a
    /// delta or releasing its pending charge. Invoke the handler outside both locks.
    func finalTailOffer(for successor: MeetingPCMProgressiveWindow, start: Int, end: Int) -> (@Sendable () async -> Void)? {
        let handler = self.lock.withLock {
            self.terminalError == nil && self.speechBoundarySample == start ? self.finalTailHandler : nil
        }
        guard let handler else { return nil }
        let samples = successor.lock.withLock {
            successor.endsRecording && !successor.deliveredAny && successor.terminalError == nil ? successor.pending : []
        }
        guard !samples.isEmpty, end - start == samples.count else { return nil }
        return { await handler(samples, start) }
    }

    /// The recognizer calls this sequentially after consuming a nonfinal update. Evidence
    /// covers the entire trailing pause through that immutable prefix, including its right
    /// edge. Capture can keep appending while the query awaits; the consumer atomically moves
    /// all not-yet-delivered suffix PCM to the next window before sealing this exact prefix.
    func sealAtSpeechBoundaryIfConfident(totalFrames: Int, offset: TimeInterval) async -> Bool {
        guard let silenceFrames = self.pauseEndpointSilenceFrames,
              let sealAtSpeechBoundary, totalFrames >= silenceFrames,
              offset.isFinite, offset >= 0, !Task.isCancelled,
              self.lock.withLock({ self.canSealDeliveredPrefixLocked(totalFrames) }) else { return false }
        let end = offset + Double(totalFrames) / 16_000
        guard await self.confidentlyNonSpeech(start: end - Double(silenceFrames) / 16_000, end: end),
              !Task.isCancelled else { return false }
        return sealAtSpeechBoundary(self, totalFrames, offset)
    }

    /// Call sequentially, after the prior inference has joined. Cancellation closes this window
    /// and wakes its sole waiter; the existing consumer then joins the recognizer on failure.
    func next() async throws -> MeetingPCMWindowUpdate? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = self.lock.withLock { () -> Result<MeetingPCMWindowUpdate?, Error>? in
                    if let result = self.takeUpdateLocked() { return result }
                    guard self.waiter == nil else { return .failure(MeetingMemoryAudioError.invalidPCM) }
                    self.waiter = continuation
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            self.cancel(CancellationError())
        }
    }

    fileprivate var totalFrames: Int { self.lock.withLock { self.acceptedFrames } }
    fileprivate var consumedFinal: Bool { self.lock.withLock { self.deliveredFinal } }

    fileprivate func append(_ samples: UnsafeBufferPointer<Float>, isFinal: Bool) {
        let delivery = self.lock.withLock { () -> (CheckedContinuation<MeetingPCMWindowUpdate?, Error>, Result<MeetingPCMWindowUpdate?, Error>)? in
            guard !self.sealed, self.terminalError == nil else { return nil }
            self.pending.append(contentsOf: samples)
            self.acceptedFrames += samples.count
            self.sealed = isFinal
            return self.takeWaitingDeliveryLocked()
        }
        if let (continuation, result) = delivery { continuation.resume(with: result) }
    }

    fileprivate func seal(endingRecording: Bool = false) {
        let delivery = self.lock.withLock { () -> (CheckedContinuation<MeetingPCMWindowUpdate?, Error>, Result<MeetingPCMWindowUpdate?, Error>)? in
            self.sealed = true
            self.endsRecording = endingRecording
            return self.takeWaitingDeliveryLocked()
        }
        if let (continuation, result) = delivery { continuation.resume(with: result) }
    }

    /// Caller holds the consumer lock, preserving its existing consumer-to-window lock order.
    /// Moving this array transfers suffix ownership without copying the delivered prefix.
    fileprivate func detachSuffixAndSeal(totalFrames: Int, boundarySample: Int) -> [Float]? {
        self.lock.withLock {
            guard self.canSealDeliveredPrefixLocked(totalFrames) else { return nil }
            let suffix = self.pending
            self.pending = []
            self.acceptedFrames = totalFrames
            self.sealed = true
            self.speechBoundarySample = boundarySample
            return suffix
        }
    }

    private func canSealDeliveredPrefixLocked(_ totalFrames: Int) -> Bool {
        self.terminalError == nil && !self.sealed && !self.deliveredFinal
            && self.deliveredAny && self.deliveredFrames == totalFrames && self.waiter == nil
    }

    fileprivate func cancel(_ error: Error) {
        let continuation = self.lock.withLock { () -> CheckedContinuation<MeetingPCMWindowUpdate?, Error>? in
            guard self.terminalError == nil else { return nil }
            self.terminalError = error
            self.pending = []
            let continuation = self.waiter
            self.waiter = nil
            return continuation
        }
        continuation?.resume(throwing: error)
    }

    // Caller holds the window lock. Resetting the array transfers ownership without retaining
    // its storage here, so later microphone callbacks cannot mutate an inference prefix.
    private func takeUpdateLocked() -> Result<MeetingPCMWindowUpdate?, Error>? {
        if let terminalError { return .failure(terminalError) }
        if self.deliveredFinal { return .success(nil) }
        let threshold = self.deliveredAny ? self.intervalFrames : self.initialFrames
        guard self.sealed || self.pending.count >= threshold else { return nil }
        let update = MeetingPCMWindowUpdate(
            samples: self.pending,
            totalFrames: self.acceptedFrames,
            isFinal: self.sealed,
            endsRecording: self.endsRecording,
            speechBoundarySample: self.speechBoundarySample
        )
        self.pending = []
        self.deliveredAny = true
        self.deliveredFrames = self.acceptedFrames
        self.deliveredFinal = self.sealed
        return .success(update)
    }

    private func takeWaitingDeliveryLocked() -> (CheckedContinuation<MeetingPCMWindowUpdate?, Error>, Result<MeetingPCMWindowUpdate?, Error>)? {
        guard let waiter, let result = self.takeUpdateLocked() else { return nil }
        self.waiter = nil
        return (waiter, result)
    }
}

/// Bounded PCM transport underneath MeetingProcessingPipeline. The budget includes the input
/// tail, queued jobs AND in-flight recognition. A checkpoint retains only text, and remains
/// serialized with recognition. The default 60-second ceiling is 3,840,000 PCM bytes, regardless
/// of meeting duration, allowing short native model/IO stalls without an expanding queue.
/// A full budget does not end live transcription. The consumer sheds new packets, which the
/// recording keeps, seals the open window like a source gap, and admits audio again once the
/// worker has drained the backlog to half the budget. Each episode is counted and reported
/// once. Invalid PCM, a changed format, a failed recognizer and an episode longer than the
/// shed bound stay terminal. There is no audio file operation,
/// path, materializer or provider-selection switch anywhere in this consumer.
private final nonisolated class MeetingPipelineMemoryAudioConsumer: MeetingMemoryAudioConsuming, @unchecked Sendable {
    fileprivate enum Recognition: Sendable {
        case sealed(@Sendable ([Float], TimeInterval) async throws -> MeetingPCMTranscriptBatch)
        case progressive(intervalSeconds: Double, @Sendable (MeetingPCMProgressiveWindow, TimeInterval) async throws -> MeetingPCMTranscriptBatch)
    }

    private enum Job: Sendable {
        case sealed([Float], TimeInterval)
        case progressive(MeetingPCMProgressiveWindow, TimeInterval)

        var start: TimeInterval {
            switch self { case .sealed(_, let start), .progressive(_, let start): return start }
        }
        var frameCount: Int {
            switch self { case .sealed(let samples, _): return samples.count
            case .progressive(let window, _): return window.totalFrames }
        }
        var progressiveWindow: MeetingPCMProgressiveWindow? {
            if case .progressive(let window, _) = self { return window }
            return nil
        }
    }

    private let lock = NSLock()
    private let chunkFrames: Int
    private let initialChunkFrames: Int
    private var emittedInitialWindow = false
    private let maximumPendingFrames: Int
    private let recognition: Recognition
    private let previewIntervalFrames: Int?
    private let nonSpeechQuery: MeetingConfidentNonSpeechQuery?
    private let endActivityInput: (@Sendable () -> Void)?
    private let sourceTimeline: MeetingPCMSourceTimeline?
    private let pauseEndpointSilenceFrames: Int?
    private let idleBoundarySeconds: Double?
    private var lastAdmissionUptime: TimeInterval = 0
    private var idleWatch: Task<Void, Never>?
    private var openProgressiveWindow: MeetingPCMProgressiveWindow?
    private var openProgressiveStart: TimeInterval = 0
    private var openProgressiveScheduled = false
    private var activeProgressiveJob: (window: MeetingPCMProgressiveWindow, offset: TimeInterval)?
    private weak var fullPredecessor: MeetingPCMProgressiveWindow?
    private var successorOffer: Task<Void, Never>?
    private let checkpoint: @Sendable (MeetingPCMTranscriptBatch) async throws -> Void
    private let didProcessWindow: (@Sendable (MeetingPCMWindowProcessingFeedback) async throws -> Void)?
    private let finalize: (@Sendable () async throws -> MeetingPCMTranscriptBatch?)?
    private let failure: @Sendable (Error) -> Void
    private let diagnostic: @Sendable (String) -> Void
    private let liveCoverageLost: (@Sendable () -> Void)?
    private let lowWaterPendingFrames: Int
    private var shed: MeetingLiveAudioShedMeter
    private var accepting = true
    private var terminalError: Error?
    private var tail: [Float] = []
    private var tailStart: TimeInterval = 0
    private var jobs: [Job] = []
    private var pendingFrames = 0
    private var peakPendingFrames = 0
    // Source offsets share the admitted PCM clock, including after fractional pause splits.
    // Converting once avoids accumulating seconds just below an already closed sample prefix.
    private var acceptedSourceFrames = 0
    private var expectedPTS: CMTime?
    private var worker: Task<Void, Never>?
    private var finishTask: Task<Void, Error>?

    var rejectionReason: String? {
        self.lock.withLock { (self.terminalError as? MeetingMemoryAudioError)?.localizedDescription }
    }

    init(chunkSeconds: Double, maximumPendingSeconds: Double, maximumShedSeconds: Double,
         initialChunkSeconds: Double?,
         confidentlyNonSpeech: MeetingConfidentNonSpeechQuery? = nil,
         endActivityInput: (@Sendable () -> Void)? = nil,
         pauseEndpointSilenceSeconds: Double? = nil,
         idleBoundarySeconds: Double? = nil,
         sourceTimeline: MeetingPCMSourceTimeline? = nil,
         recognition: Recognition,
         checkpoint: @escaping @Sendable (MeetingPCMTranscriptBatch) async throws -> Void,
         didProcessWindow: (@Sendable (MeetingPCMWindowProcessingFeedback) async throws -> Void)? = nil,
         finalize: (@Sendable () async throws -> MeetingPCMTranscriptBatch?)?,
         diagnostic: @escaping @Sendable (String) -> Void,
         liveCoverageLost: (@Sendable () -> Void)? = nil,
         failure: @escaping @Sendable (Error) -> Void) throws {
        guard chunkSeconds.isFinite, maximumPendingSeconds.isFinite,
              chunkSeconds >= 0.25, chunkSeconds <= 30,
              maximumPendingSeconds >= chunkSeconds, maximumPendingSeconds <= 120,
              maximumShedSeconds.isFinite, maximumShedSeconds >= 0, maximumShedSeconds <= 3_600 else {
            throw MeetingMemoryAudioError.invalidBudget
        }
        let initial = initialChunkSeconds ?? chunkSeconds
        guard initial.isFinite, initial >= 0.25, initial <= chunkSeconds else {
            throw MeetingMemoryAudioError.invalidBudget
        }
        self.chunkFrames = Int((chunkSeconds * 16_000).rounded())
        self.initialChunkFrames = Int((initial * 16_000).rounded())
        self.maximumPendingFrames = Int((maximumPendingSeconds * 16_000).rounded())
        self.lowWaterPendingFrames = self.maximumPendingFrames / 2
        self.shed = MeetingLiveAudioShedMeter(maximumEpisodeSeconds: maximumShedSeconds)
        self.recognition = recognition
        self.sourceTimeline = sourceTimeline
        self.endActivityInput = endActivityInput
        if let sourceTimeline, let confidentlyNonSpeech {
            self.nonSpeechQuery = { start, end in
                guard let mapped = sourceTimeline.mapInterval(start: start, end: end) else { return false }
                return await confidentlyNonSpeech(mapped.start, mapped.end)
            }
        } else { self.nonSpeechQuery = confidentlyNonSpeech }
        if let silence = pauseEndpointSilenceSeconds {
            guard silence.isFinite, silence >= 0.25, silence <= chunkSeconds else {
                throw MeetingMemoryAudioError.invalidBudget
            }
            self.pauseEndpointSilenceFrames = Int((silence * 16_000).rounded(.up))
        } else {
            self.pauseEndpointSilenceFrames = nil
        }
        if let idleBoundarySeconds {
            guard idleBoundarySeconds.isFinite, idleBoundarySeconds >= 0.1, idleBoundarySeconds <= 30 else {
                throw MeetingMemoryAudioError.invalidBudget
            }
        }
        self.idleBoundarySeconds = idleBoundarySeconds
        switch recognition {
        case .sealed: self.previewIntervalFrames = nil
        case .progressive(let interval, _):
            guard interval.isFinite, interval >= 0.25, interval <= chunkSeconds else {
                throw MeetingMemoryAudioError.invalidBudget
            }
            self.previewIntervalFrames = Int((interval * 16_000).rounded())
        }
        self.checkpoint = checkpoint
        self.didProcessWindow = didProcessWindow
        self.finalize = finalize
        self.failure = failure
        self.diagnostic = diagnostic
        self.liveCoverageLost = liveCoverageLost
        if self.previewIntervalFrames == nil { self.tail.reserveCapacity(self.chunkFrames) }
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer) -> Bool { self.admit(sampleBuffer) != .rejected }

    func admit(_ sampleBuffer: CMSampleBuffer) -> MeetingMemoryAudioAdmission {
        var rejected: Error?
        var overloadNote: String?
        var announcesCoverageLoss = false
        let admission = self.lock.withLock { () -> MeetingMemoryAudioAdmission in
            guard self.accepting, self.terminalError == nil else { return .rejected }
            let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
            guard frameCount > 0, frameCount <= 65_536 else {
                rejected = frameCount > 0 ? MeetingMemoryAudioError.overload : MeetingMemoryAudioError.invalidPCM
                return .rejected
            }
            // The packet contract is checked before the budget, so a malformed packet is a
            // terminal violation even while the consumer is shedding.
            guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer),
                  let description = CMSampleBufferGetFormatDescription(sampleBuffer),
                  let contract = try? MeetingPCMFormatContract(formatDescription: description),
                  contract.sampleRate == 16_000, contract.channelCount == 1 else {
                rejected = MeetingMemoryAudioError.invalidPCM
                return .rejected
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isNumeric, pts >= .zero else {
                rejected = MeetingMemoryAudioError.invalidPCM
                return .rejected
            }
            if self.sourceTimeline == nil, let expectedPTS, abs(CMTimeGetSeconds(pts - expectedPTS)) > 1.0 / 16_000 {
                rejected = MeetingMemoryAudioError.timelineDiscontinuity
                return .rejected
            }
            guard frameCount <= Int.max - self.acceptedSourceFrames else {
                rejected = MeetingMemoryAudioError.invalidPCM
                return .rejected
            }
            // A full budget opens a shed episode. It closes only at the low-water mark, so a
            // saturated worker cannot alternate between single admitted and shed packets.
            let fits = frameCount <= self.maximumPendingFrames - self.pendingFrames
            if !fits || (self.shed.isShedding && self.pendingFrames > self.lowWaterPendingFrames) {
                if self.sourceTimeline == nil {
                    // Without a source timeline, window offsets stay on the admitted PTS clock.
                    self.expectedPTS = pts + CMTime(value: Int64(frameCount), timescale: 16_000)
                    self.acceptedSourceFrames += frameCount
                }
                switch self.shed.shed(frames: frameCount, sampleRate: 16_000) {
                case .started:
                    // The worker must never wait for audio that is being withheld.
                    self.sealSourceBoundaryLocked()
                    self.startWorkerIfNeededLocked()
                    announcesCoverageLoss = self.shed.episodes == 1
                    overloadNote = "overload state=shedding episode=\(self.shed.episodes) pendingFrames=\(self.pendingFrames) budgetFrames=\(self.maximumPendingFrames) resumeAtFrames=\(self.lowWaterPendingFrames)"
                case .continued: break
                case .exhausted:
                    rejected = MeetingMemoryAudioError.overload
                    return .rejected
                }
                return .shed
            }
            guard let copied = MeetingLiveSampleCopy.copy(sampleBuffer),
                  let data = copied.buffer.floatChannelData?[0] else {
                rejected = MeetingMemoryAudioError.invalidPCM
                return .rejected
            }
            let sourceStartFrame = self.acceptedSourceFrames
            guard (0..<frameCount).allSatisfy({ data[$0].isFinite }) else {
                rejected = MeetingMemoryAudioError.invalidPCM
                return .rejected
            }
            let recovered = self.shed.resume()
            if let sourceTimeline {
                do {
                    var mapping = MeetingCaptureClockMetadata.read(from: sampleBuffer)?.mapping
                    // Withheld packets are unknown time for the compact clock, like a muted
                    // interval: the first admitted packet starts a new measured span.
                    if recovered != nil, mapping?.spans.isEmpty == false {
                        mapping?.spans[0].discontinuityBefore = true
                    }
                    if try sourceTimeline.record(sourceStartSample: sourceStartFrame, frameCount: frameCount,
                        presentationTime: CMTimeGetSeconds(pts), clockMapping: mapping) {
                        self.sealSourceBoundaryLocked()
                    }
                } catch {
                    rejected = error
                    return .rejected
                }
            }
            if let recovered {
                overloadNote = "overload state=recovered episode=\(self.shed.episodes) \(recovered.logFields) pendingFrames=\(self.pendingFrames) budgetFrames=\(self.maximumPendingFrames)"
            }
            self.expectedPTS = pts + CMTime(value: Int64(frameCount), timescale: 16_000)
            self.acceptedSourceFrames += frameCount
            self.pendingFrames += frameCount
            self.peakPendingFrames = max(self.peakPendingFrames, self.pendingFrames)
            var position = 0
            while position < frameCount {
                if let intervalFrames = self.previewIntervalFrames {
                    if self.openProgressiveWindow == nil {
                        self.openProgressiveWindow = self.makeProgressiveWindow(intervalFrames: intervalFrames)
                        self.openProgressiveStart = Double(sourceStartFrame + position) / 16_000
                        self.openProgressiveScheduled = false
                    }
                    let window = self.openProgressiveWindow!
                    let priorFrames = window.totalFrames
                    let count = min(self.chunkFrames - priorFrames, frameCount - position)
                    let isFinal = priorFrames + count == self.chunkFrames
                    window.append(UnsafeBufferPointer(start: data.advanced(by: position), count: count), isFinal: isFinal)
                    position += count
                    if !self.openProgressiveScheduled, window.totalFrames >= self.initialChunkFrames {
                        self.jobs.append(.progressive(window, self.openProgressiveStart))
                        self.openProgressiveScheduled = true
                    }
                    if priorFrames < MeetingPCMProgressiveWindow.successorFrames,
                       priorFrames + count >= MeetingPCMProgressiveWindow.successorFrames,
                       self.shed.episodes == 0, let active = self.activeProgressiveJob,
                       self.fullPredecessor === active.window, self.successorOffer == nil,
                       let offer = active.window.successorOffer(from: window, start: sourceStartFrame + position - (priorFrames + count)) {
                        self.successorOffer = Task(priority: .utility) { await offer() }
                    }
                    if isFinal {
                        self.fullPredecessor = window
                        self.openProgressiveWindow = nil
                    }
                } else {
                    let windowFrames = self.emittedInitialWindow ? self.chunkFrames : self.initialChunkFrames
                    if self.tail.isEmpty { self.tailStart = Double(sourceStartFrame + position) / 16_000 }
                    let count = min(windowFrames - self.tail.count, frameCount - position)
                    self.tail.append(contentsOf: UnsafeBufferPointer(start: data.advanced(by: position), count: count))
                    position += count
                    if self.tail.count == windowFrames {
                        self.jobs.append(.sealed(self.tail, self.tailStart))
                        self.emittedInitialWindow = true
                        self.tail = []
                        self.tail.reserveCapacity(self.chunkFrames)
                    }
                }
            }
            self.startWorkerIfNeededLocked()
            self.watchForIdleSourceLocked()
            return .accepted
        }
        if let overloadNote { self.diagnostic(overloadNote) }
        if announcesCoverageLoss { self.liveCoverageLost?() }
        if let rejected { self.fail(rejected) }
        return admission
    }

    /// Called with the transport lock held. A measured source gap is an ASR boundary,
    /// not acoustic silence. The next job retains the contiguous compact inference clock.
    private func sealSourceBoundaryLocked() {
        self.fullPredecessor = nil
        if let window = self.openProgressiveWindow {
            window.seal()
            if !self.openProgressiveScheduled { self.jobs.append(.progressive(window, self.openProgressiveStart)) }
            self.openProgressiveWindow = nil
            self.openProgressiveScheduled = false
        }
        if !self.tail.isEmpty {
            self.jobs.append(.sealed(self.tail, self.tailStart))
            self.tail = []
            self.emittedInitialWindow = true
        }
    }

    /// Called with the transport lock held. A muted, paused or lost source delivers no further
    /// packets, so no later source gap can close its last words. One task watches the open
    /// window; packets only move its deadline. Audio that was merely late opens the next window.
    private func watchForIdleSourceLocked() {
        guard let idleBoundarySeconds else { return }
        self.lastAdmissionUptime = ProcessInfo.processInfo.systemUptime
        guard self.idleWatch == nil, self.openProgressiveWindow != nil else { return }
        self.idleWatch = Task(priority: .userInitiated) { [weak self] in
            var wait = idleBoundarySeconds
            while true {
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                guard let remaining = self?.sealIdleSource(after: idleBoundarySeconds) else { return }
                wait = remaining
            }
        }
    }

    /// Returns the time left until the open window would be idle, or nil once there is nothing to watch.
    private func sealIdleSource(after idleSeconds: Double) -> Double? {
        let (remaining, sealedFrames) = self.lock.withLock { () -> (Double?, Int?) in
            guard self.accepting, self.terminalError == nil, let window = self.openProgressiveWindow else {
                self.idleWatch = nil
                return (nil, nil)
            }
            let remaining = self.lastAdmissionUptime + idleSeconds - ProcessInfo.processInfo.systemUptime
            guard remaining <= 0 else { return (max(remaining, 0.01), nil) }
            let frames = window.totalFrames
            self.sealSourceBoundaryLocked()
            self.startWorkerIfNeededLocked()
            self.idleWatch = nil
            return (nil, frames)
        }
        if let sealedFrames { self.diagnostic("source_idle window sealed frames=\(sealedFrames)") }
        return remaining
    }

    // Only the consumer mutates capture window ownership. Endpointing adds no worker or
    // per-packet task, and every suffix frame remains charged to the same pending budget.
    private func makeProgressiveWindow(intervalFrames: Int, pending: [Float] = []) -> MeetingPCMProgressiveWindow {
        MeetingPCMProgressiveWindow(initialFrames: self.initialChunkFrames,
            intervalFrames: intervalFrames, confidentlyNonSpeech: self.nonSpeechQuery,
            pauseEndpointSilenceFrames: self.pauseEndpointSilenceFrames, pending: pending,
            sealAtSpeechBoundary: { [weak self] window, frames, offset in
                self?.sealDeliveredSpeechBoundary(window: window, frames: frames, offset: offset) ?? false
            })
    }

    private func sealDeliveredSpeechBoundary(window: MeetingPCMProgressiveWindow, frames: Int, offset: TimeInterval) -> Bool {
        self.lock.withLock {
            guard self.accepting, self.terminalError == nil,
                  self.openProgressiveWindow === window, self.openProgressiveStart == offset,
                  let intervalFrames = self.previewIntervalFrames else { return false }
            let boundarySample = Int((offset * 16_000).rounded()) + frames
            guard let suffix = window.detachSuffixAndSeal(totalFrames: frames,
                boundarySample: boundarySample) else { return false }
            self.fullPredecessor = nil
            self.openProgressiveWindow = nil
            self.openProgressiveScheduled = false
            if !suffix.isEmpty {
                let successor = self.makeProgressiveWindow(intervalFrames: intervalFrames, pending: suffix)
                self.openProgressiveWindow = successor
                self.openProgressiveStart = Double(boundarySample) / 16_000
                if suffix.count >= self.initialChunkFrames {
                    self.jobs.append(.progressive(successor, self.openProgressiveStart))
                    self.openProgressiveScheduled = true
                }
            }
            return true
        }
    }

    /// Stop may lend the active window's unread suffix or the immediate successor
    /// of a measured pause. Both still take the ordinary recognition and checkpoint path.
    private func offerFinalTail() async {
        let offer = self.lock.withLock { () -> (@Sendable () async -> Void)? in
            guard self.terminalError == nil, self.shed.episodes == 0, let active = self.activeProgressiveJob else { return nil }
            if self.jobs.isEmpty {
                guard let start = Int(exactly: (active.offset * 16_000).rounded()) else { return nil }
                return active.window.finalTailOffer(windowStart: start, end: self.acceptedSourceFrames)
            }
            guard self.jobs.count == 1, case let .progressive(window, offset) = self.jobs[0] else { return nil }
            let start = Int((offset * 16_000).rounded())
            return active.window.finalTailOffer(for: window, start: start, end: self.acceptedSourceFrames)
        }
        await offer?()
    }

    /// Closing is synchronous, then the finite tail and already accepted work are joined. A
    /// cancelled caller cannot release model residency while this consumer still owns inference.
    func finish() async throws {
        let task = self.lock.withLock { () -> Task<Void, Error> in
            if let finishTask { return finishTask }
            self.accepting = false
            self.idleWatch?.cancel()
            self.idleWatch = nil
            if !self.tail.isEmpty, self.terminalError == nil {
                self.jobs.append(.sealed(self.tail, self.tailStart))
                self.tail = []
            }
            if let window = self.openProgressiveWindow, self.terminalError == nil {
                window.seal(endingRecording: true)
                if !self.openProgressiveScheduled { self.jobs.append(.progressive(window, self.openProgressiveStart)) }
                self.openProgressiveWindow = nil
            }
            self.startWorkerIfNeededLocked()
            let worker = self.worker
            // Stop can arrive before the backlog reached the low-water mark.
            let openShed = self.terminalError == nil ? self.shed.resume() : nil
            let shedFrames = self.shed.total.frames
            let shedEpisodes = self.shed.episodes
            let task = Task { [self] in
                // Capture joins the source and its finite converter tail before
                // finish(). Signal only here, never at a pause or a full window.
                self.endActivityInput?()
                await self.offerFinalTail()
                if let openShed {
                    self.diagnostic("overload state=ended episode=\(shedEpisodes) \(openShed.logFields) budgetFrames=\(self.maximumPendingFrames)")
                }
                // Caller cancellation cannot abandon already owned recognition or privacy tails.
                await worker?.value
                let priorError = self.lock.withLock { self.terminalError }
                do {
                    if let finalize, var batch = try await finalize() {
                        // Withheld audio is in the recording but not in this transcript.
                        if priorError != nil || shedFrames > 0 { batch.isComplete = false }
                        if !batch.segments.isEmpty || !batch.speakers.isEmpty || !batch.speakerRevisions.isEmpty
                            || batch.protectedSourceThroughSample != nil || !batch.protectedSourceIntervals.isEmpty {
                            try await self.checkpoint(batch)
                        }
                    }
                } catch {
                    self.fail(error)
                    throw error
                }
                if let priorError { throw priorError }
            }
            self.finishTask = task
            return task
        }
        try await task.value
    }

    // Caller must hold lock. One worker serializes inference AND durable checkpoints.
    private func startWorkerIfNeededLocked() {
        guard self.worker == nil, !self.jobs.isEmpty, self.terminalError == nil else { return }
        self.worker = Task(priority: .userInitiated) { [self] in
            await self.consumeJobs()
        }
    }

    /// This async scope ends before checkpoint IO starts, so no Job, PCM array or
    /// progressive window remains retained by the worker while it saves text.
    private func recognizeNextJob() async throws -> (batch: MeetingPCMTranscriptBatch, start: TimeInterval, frames: Int, elapsed: Int)? {
        guard let job = self.lock.withLock({ () -> Job? in
            guard self.terminalError == nil, !self.jobs.isEmpty else {
                self.worker = nil
                return nil
            }
            let job = self.jobs.removeFirst()
            self.activeProgressiveJob = job.progressiveWindow.map { ($0, job.start) }
            return job
        }) else { return nil }
        let started = ProcessInfo.processInfo.systemUptime
        try Task.checkCancellation()
        let batch: MeetingPCMTranscriptBatch
        switch (self.recognition, job) {
        case (.sealed(let recognize), .sealed(let samples, let start)):
            batch = try await recognize(samples, start)
        case (.progressive(_, let recognize), .progressive(let window, let start)):
            do {
                batch = try await recognize(window, start)
            } catch {
                await self.joinSuccessorOffer(cancelling: true)
                throw error
            }
            await self.joinSuccessorOffer(cancelling: false)
            guard window.consumedFinal else { throw MeetingMemoryAudioError.invalidPCM }
        default: throw MeetingMemoryAudioError.invalidPCM
        }
        try Task.checkCancellation()
        return (batch, job.start, job.frameCount, Int((ProcessInfo.processInfo.systemUptime - started) * 1000))
    }

    /// Join only the loan handoff. The speaker worker owns and joins native inference.
    private func joinSuccessorOffer(cancelling: Bool) async {
        let task = self.lock.withLock {
            defer { self.successorOffer = nil }
            return self.successorOffer
        }
        if cancelling { task?.cancel() }
        await task?.value
    }

    private func consumeJobs() async {
        do {
            while let result = try await self.recognizeNextJob() {
                self.lock.withLock {
                    self.pendingFrames = max(0, self.pendingFrames - result.frames)
                    self.activeProgressiveJob = nil
                }
                try Task.checkCancellation()
                let recognized = ProcessInfo.processInfo.systemUptime
                try await self.checkpoint(result.batch)
                let checkpointMs = Int((ProcessInfo.processInfo.systemUptime - recognized) * 1000)
                let pending = self.lock.withLock { (self.pendingFrames, self.peakPendingFrames) }
                try await self.didProcessWindow?(.init(sourceStartSample: Int((result.start * 16_000).rounded()),
                    sourceFrameCount: result.frames, chargedPendingFrames: pending.0,
                    maximumPendingFrames: self.maximumPendingFrames))
                // A growing-window callback also waits for future capture, unlike sealed ASR.
                let timingLabel = self.previewIntervalFrames == nil ? "inferenceMs" : "windowMs"
                self.diagnostic("window offset=\(result.start) frames=\(result.frames) \(timingLabel)=\(result.elapsed) checkpointMs=\(checkpointMs) pendingFrames=\(pending.0) peakPendingFrames=\(pending.1) budgetFrames=\(self.maximumPendingFrames)")
            }
        } catch {
            self.fail(error)
            self.lock.withLock { self.activeProgressiveJob = nil; self.worker = nil }
        }
    }

    private func fail(_ error: Error) {
        let pending = self.lock.withLock { () -> (Int, Int, String)? in
            guard self.terminalError == nil else { return nil }
            let state = (self.pendingFrames, self.jobs.count, self.shed.open.map { " \($0.logFields)" } ?? "")
            self.terminalError = error
            self.accepting = false
            self.idleWatch?.cancel()
            self.idleWatch = nil
            self.tail.removeAll(keepingCapacity: false)
            self.openProgressiveWindow?.cancel(error)
            self.activeProgressiveJob?.window.cancel(error)
            self.jobs.forEach { $0.progressiveWindow?.cancel(error) }
            self.openProgressiveWindow = nil
            self.jobs.removeAll(keepingCapacity: false)
            self.pendingFrames = 0
            self.worker?.cancel()
            self.successorOffer?.cancel()
            return state
        }
        if let pending {
            let kind: String
            switch error as? MeetingMemoryAudioError {
            case .overload: kind = "overload"
            case .invalidPCM: kind = "invalid_pcm"
            case .invalidBudget: kind = "invalid_budget"
            case .timelineDiscontinuity: kind = "timeline_discontinuity"
            case nil:
                if let timelineFailure = error as? MeetingPCMSourceTimeline.Failure {
                    kind = "source_timeline_\(timelineFailure.rawValue)"
                } else { kind = String(reflecting: type(of: error)) }
            }
            self.diagnostic("stopped errorKind=\(kind) pendingFrames=\(pending.0) queuedWindows=\(pending.1) budgetFrames=\(self.maximumPendingFrames)\(pending.2)")
            self.failure(error)
        }
    }
}

/// The recording owns its RAM archive independently of optional live recognition. A slow or
/// failed recognizer can catch up after Stop without stopping capture or losing accepted audio.
/// Audio the live recognizer shed is in the archive, so it also requests the complete replay.
/// Only archive/PCM errors reject capture. This does not create a file fallback.
final nonisolated class MeetingArchivedMemoryAudioConsumer: MeetingMemoryAudioConsuming, @unchecked Sendable {
    private let lock = NSLock()
    private let archive: MeetingMemoryAudioArchive
    private let speech: any MeetingMemoryAudioConsuming
    private var accepting = true
    private var rejectedSpeech = false
    private var shedSpeech = false
    private var archiveFailure: Error?
    private var expectedPTS: CMTime?
    private var finishing: Task<Void, Error>?

    init(archive: MeetingMemoryAudioArchive, speech: any MeetingMemoryAudioConsuming) {
        self.archive = archive
        self.speech = speech
    }

    var requiresSpeechReplay: Bool { self.lock.withLock { self.rejectedSpeech || self.shedSpeech } }
    var rejectionReason: String? { self.lock.withLock { self.archiveFailure?.localizedDescription } }

    func enqueue(_ sampleBuffer: CMSampleBuffer) -> Bool {
        self.lock.withLock {
            guard self.accepting, self.archiveFailure == nil else { return false }
            do {
                let frames = CMSampleBufferGetNumSamples(sampleBuffer)
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                guard frames > 0, frames <= 65_536, pts.isNumeric, pts >= .zero,
                      let description = CMSampleBufferGetFormatDescription(sampleBuffer),
                      let contract = try? MeetingPCMFormatContract(formatDescription: description),
                      contract.sampleRate == 16_000, contract.channelCount == 1,
                      let copied = MeetingLiveSampleCopy.copy(sampleBuffer),
                      let data = copied.buffer.floatChannelData?[0] else { throw MeetingMemoryAudioError.invalidPCM }
                if let expectedPTS, abs(CMTimeGetSeconds(pts - expectedPTS)) > 1.0 / 16_000 {
                    throw MeetingMemoryAudioError.timelineDiscontinuity
                }
                try self.archive.append(UnsafeBufferPointer(start: data, count: Int(copied.buffer.frameLength)))
                self.expectedPTS = pts + CMTime(value: Int64(frames), timescale: 16_000)
                if !self.rejectedSpeech {
                    switch self.speech.admit(sampleBuffer) {
                    case .accepted: break
                    case .shed: self.shedSpeech = true
                    case .rejected: self.rejectedSpeech = true
                    }
                }
                return true
            } catch {
                self.archiveFailure = error
                self.accepting = false
                return false
            }
        }
    }

    func finish() async throws {
        let task = self.lock.withLock { () -> Task<Void, Error> in
            if let finishing { return finishing }
            self.accepting = false
            let task = Task { [self] in
                do { try self.archive.seal() }
                catch { self.lock.withLock { self.archiveFailure = self.archiveFailure ?? error } }
                // Join inference even when archive sealing failed. An ASR/privacy failure
                // requests a fresh, complete replay after Stop, never raw-text publication.
                do { try await self.speech.finish() }
                catch { self.lock.withLock { self.rejectedSpeech = true } }
                if let failure = self.lock.withLock({ self.archiveFailure }) { throw failure }
            }
            self.finishing = task
            return task
        }
        try await task.value
    }
}
