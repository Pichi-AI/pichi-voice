import Foundation

/// Runs the speaker model beside the recognizer instead of before it.
///
/// On an iPhone or iPad one step of this model takes seconds, and the recognizer shares one
/// worker with it. Speaker labels may come a little later, words may not. Input is accepted at
/// once and scored in order by one task; the answer carries the activity known so far, with the
/// same clocks as before. Only a speaker model that falls far behind holds the worker.
actor MeetingDiarizerBesideRecognition: MeetingIncrementalNemotronDiarizerSession {
    /// Audio that may wait for its speakers.
    static let maximumLag = 20 * 16_000
    private static let maximumPortion = 320_000

    private let session: any MeetingIncrementalNemotronDiarizerSession
    private let maximumLag: Int
    private var waiting: [Float] = []
    private var accepted = 0
    /// A loan never advances the controller's source or activity clock until
    /// the controller has checked the same samples in its ordinary delivery.
    private nonisolated struct OfferedPCM {
        let start: Int
        let samples: [Float]
        var end: Int { self.start + self.samples.count }
        var score: MeetingIncrementalDiarizationUpdate?
    }
    private var offeredTail: OfferedPCM?
    private var livePrefix: OfferedPCM?
    /// Native work is over, but ASR can still protect the last two windows.
    /// Report a speculative failure only at the ordinary join point.
    private var terminalFailure: (any Error)?
    private var retainedFrom = 0
    /// The native clock advances only once the worker has applied the requested discard.
    private var releasedThrough = 0
    private enum End { case recording, flushing, joining }
    private var end = End.recording
    /// Hold the result apart from the last live clock used to admit discards until the join.
    private var terminal: MeetingIncrementalDiarizationUpdate?
    private var latest = MeetingIncrementalDiarizationUpdate(activity: [], acceptedThroughSample: 0,
        processedThroughSample: 0, retainedFromSample: 0, isFinal: false)
    private var step: Task<Void, Never>?
    private var failure: (any Error)?
    private var closed = false

    init(_ session: any MeetingIncrementalNemotronDiarizerSession, maximumLag: Int = maximumLag) {
        self.session = session
        self.maximumLag = maximumLag
    }

    /// On iPhone and iPad the speakers of one source are found beside the recognizer. Two sources
    /// share one native admission, which already keeps the models apart.
    static func placed(_ session: any MeetingIncrementalNemotronDiarizerSession,
                       sharesInference: Bool) -> any MeetingIncrementalNemotronDiarizerSession {
        #if os(iOS)
        sharesInference ? session : MeetingDiarizerBesideRecognition(session)
        #else
        session
        #endif
    }

    func appendStreaming(_ samples: [Float], sourceStartSample: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        try self.requireOpen()
        guard self.end == .recording else { throw MeetingIncrementalDiarizationError.alreadyFinished }
        guard !samples.isEmpty, samples.count <= Self.maximumPortion else { throw MeetingIncrementalDiarizationError.invalidInput }
        guard sourceStartSample == self.accepted else { throw MeetingIncrementalDiarizationError.nonContiguousInput }
        if let prefix = self.livePrefix, self.accepted == prefix.start {
            guard samples.elementsEqual(prefix.samples, by: { $0.bitPattern == $1.bitPattern }) else {
                throw MeetingIncrementalDiarizationError.invalidInput
            }
            self.accepted += samples.count
            // An ordinary append within budget cannot observe its own score.
            // Preserve the same evidence boundary even if inference finished early.
            let previous = self.snapshot()
            if let score = prefix.score {
                self.latest = score
                self.livePrefix = nil
            }
            return previous
        }
        if let terminalFailure, let prefix = self.livePrefix {
            // Let ASR protect this window, without queuing more native work.
            guard self.accepted - prefix.start + samples.count <= Self.maximumPortion else { throw terminalFailure }
            self.accepted += samples.count
            return self.snapshot()
        }
        if let tail = self.offeredTail {
            guard self.accepted < tail.end else { throw MeetingIncrementalDiarizationError.alreadyFinished }
            let expected = tail.samples.dropFirst(self.accepted - tail.start).prefix(samples.count)
            guard samples.elementsEqual(expected, by: { $0.bitPattern == $1.bitPattern }) else {
                throw MeetingIncrementalDiarizationError.invalidInput
            }
            self.accepted += samples.count
            // A normal append within the lag budget returns before its own score.
            // Keep that view for owner collection even on the last acknowledgement.
            return self.snapshot()
        }
        self.waiting.append(contentsOf: samples)
        self.accepted += samples.count
        self.startStep()
        if self.accepted - self.latest.processedThroughSample > self.maximumLag {
            // Waiting also raises the priority of the step to that of the recognizer.
            await self.joinStep()
            try self.requireOpen()
        }
        return self.snapshot()
    }

    var isIdle: Bool { self.step == nil && self.waiting.isEmpty }

    /// While ASR closes a full window, start the next ordinary owner slice early.
    /// Only borrow into an idle worker. A busy model already has useful work to do.
    func offerLivePrefix(_ samples: [Float], sourceStartSample: Int) -> Bool {
        guard !Task.isCancelled, !self.closed, self.failure == nil, self.terminalFailure == nil,
              self.end == .recording, self.isIdle,
              self.livePrefix == nil, self.offeredTail == nil, sourceStartSample == self.accepted,
              samples.count == MeetingPCMProgressiveWindow.successorFrames,
              self.accepted - self.latest.processedThroughSample + samples.count <= self.maximumLag else { return false }
        self.livePrefix = OfferedPCM(start: sourceStartSample, samples: samples)
        self.startStep()
        return true
    }

    /// The preceding window may checkpoint while a later speaker step has
    /// already failed. Report it after the affected text is protected, or at EOF.
    func checkPrefixFailure(afterWindowStartingAt start: Int) throws {
        if let terminalFailure, let prefix = self.livePrefix, prefix.start <= start { throw terminalFailure }
    }

    /// Longer loans can hide live evidence between the owner's one-second slices.
    /// Only combine them when the entire recording is still before the first possible
    /// activity update, even if the native worker has not caught up with us.
    private func canOfferTail(count: Int) -> Bool {
        if count <= 2 * 16_000 { return true }
        let limit = min(10 * 16_000, self.session.initialUnscoredSamples)
        return self.latest.processedThroughSample == 0 && self.accepted <= limit && count <= limit - self.accepted
    }

    /// Reserve the last append and flush together, or leave normal delivery untouched.
    /// Neither accepting this offer nor scoring it advances the recognizer's clock.
    func offerFinalTail(_ samples: [Float], sourceStartSample: Int) -> Bool {
        guard !Task.isCancelled, !self.closed, self.failure == nil, self.end == .recording,
              self.livePrefix == nil, self.offeredTail == nil, sourceStartSample == self.accepted,
              !samples.isEmpty, self.canOfferTail(count: samples.count),
              self.accepted - self.latest.processedThroughSample + samples.count <= self.maximumLag else { return false }
        self.offeredTail = OfferedPCM(start: sourceStartSample, samples: samples)
        self.startStep()
        return true
    }

    /// Stop has handed off all source PCM. Let the same worker flush the right context
    /// while ASR seals its last phrase. Only finishStreaming can publish the result.
    /// The last words still come first: the page opens with them, and its speakers follow. So this work
    /// keeps its low priority until finishStreaming waits for it, which raises it.
    func startFinishing(totalSamples: Int) throws {
        try self.requireOpen()
        guard self.end == .recording else { throw MeetingIncrementalDiarizationError.alreadyFinished }
        guard totalSamples == self.accepted, totalSamples >= (self.livePrefix?.end ?? 0) else {
            throw MeetingIncrementalDiarizationError.nonContiguousInput
        }
        if let tail = self.offeredTail {
            guard totalSamples == tail.end else { throw MeetingIncrementalDiarizationError.nonContiguousInput }
            if let score = tail.score {
                self.latest = score
                self.offeredTail = nil
            }
        }
        self.end = .flushing
        if self.terminal == nil { self.startStep() }
    }

    func finishStreaming(totalSamples: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        guard self.end != .joining else { throw MeetingIncrementalDiarizationError.alreadyFinished }
        guard totalSamples == self.accepted else { throw MeetingIncrementalDiarizationError.nonContiguousInput }
        if self.end == .recording { try self.startFinishing(totalSamples: totalSamples) }
        self.end = .joining
        await self.joinStep()
        try self.requireOpen()
        if let terminalFailure { throw terminalFailure }
        guard let terminal else { throw MeetingIncrementalDiarizationError.invalidWatermark }
        self.latest = terminal
        self.terminal = nil
        return self.snapshot()
    }

    private func snapshot() -> MeetingIncrementalDiarizationUpdate {
        var activity = self.latest.activity
        if self.retainedFrom > self.latest.retainedFromSample {
            let floor = Double(self.retainedFrom) / 16_000
            activity = activity.compactMap {
                $0.end > floor ? .init(slotIndex: $0.slotIndex, start: max(floor, $0.start), end: $0.end) : nil
            }
            // A late acknowledgement can tie the starts of newly mature voices.
            // Match the order a native snapshot at that floor would use.
            if self.latest.isFinal {
                activity.sort { $0.start == $1.start ? $0.slotIndex < $1.slotIndex : $0.start < $1.start }
            }
        }
        return .init(
            activity: activity,
            acceptedThroughSample: self.accepted,
            processedThroughSample: self.latest.processedThroughSample,
            retainedFromSample: self.retainedFrom,
            isFinal: self.latest.isFinal
        )
    }

    /// The model is busy during a step, so it learns about released activity after it.
    func discardActivity(beforeSample: Int) async throws {
        try self.requireOpen()
        guard beforeSample >= self.retainedFrom, beforeSample <= self.latest.processedThroughSample else {
            throw MeetingIncrementalDiarizationError.invalidWatermark
        }
        self.retainedFrom = beforeSample
        if self.step == nil, self.retainedFrom > self.releasedThrough {
            self.startStep()
            await self.joinStep()
            try self.requireOpen()
        }
    }

    func cleanupStreaming() async {
        self.closed = true
        self.step?.cancel()
        await self.step?.value
        self.waiting.removeAll(keepingCapacity: false)
        self.offeredTail = nil
        self.livePrefix = nil
        self.terminalFailure = nil
        self.terminal = nil
        await self.session.cleanupStreaming()
    }

    func diarize(samples: [Float]) async throws -> [MeetingNemotronSpeakerSegment] {
        try await self.session.diarize(samples: samples)
    }

    func diarize(source: any MeetingPCMReplaySource) async throws -> [MeetingNemotronSpeakerSegment] {
        try await self.session.diarize(source: source)
    }

    private func requireOpen() throws {
        try Task.checkCancellation()
        if let failure { throw failure }
        guard !self.closed else { throw MeetingIncrementalDiarizationError.closed }
    }

    /// A cancelled recording does not wait until all of the audio is scored: the model looks for
    /// cancellation between its chunks.
    private func joinStep() async {
        guard let step else { return }
        await withTaskCancellationHandler { await step.value } onCancel: { step.cancel() }
    }

    private enum Work {
        case append([Float], start: Int)
        case discard(Int)
        case finish(Int)
    }

    private func startStep() {
        guard self.step == nil, self.failure == nil, self.terminalFailure == nil else { return }
        self.step = self.makeWorker()
    }

    // Native inference can block its thread for an entire step. Start outside the
    // actor and inherit the controller and diagnostic context of this recording.
    private nonisolated func makeWorker() -> Task<Void, Never> {
        let session = self.session
        return Task(priority: .utility) {
            while let work = await self.nextStep() {
                do {
                    try Task.checkCancellation()
                    switch work {
                    case let .append(samples, start):
                        let update = try await session.appendStreaming(samples, sourceStartSample: start)
                        try await self.scored(update, accepted: start + samples.count, final: false)
                    case let .discard(floor):
                        try await session.discardActivity(beforeSample: floor)
                        await self.released(floor)
                    case let .finish(total):
                        try await self.scored(session.finishStreaming(totalSamples: total), accepted: total, final: true)
                    }
                } catch { await self.failed(error, during: work) }
            }
        }
    }

    private func nextStep() -> Work? {
        if !self.closed, self.failure == nil, self.terminalFailure == nil {
            if self.retainedFrom > self.releasedThrough { return .discard(self.retainedFrom) }
            if let prefix = self.livePrefix, prefix.score == nil { return .append(prefix.samples, start: prefix.start) }
            if !self.waiting.isEmpty {
                let start = (self.offeredTail?.start ?? self.accepted) - self.waiting.count
                let portion = Array(self.waiting.prefix(Self.maximumPortion))
                self.waiting.removeFirst(portion.count)
                return .append(portion, start: start)
            }
            if let tail = self.offeredTail, tail.score == nil { return .append(tail.samples, start: tail.start) }
            if self.end != .recording || self.offeredTail != nil, self.terminal == nil, !self.latest.isFinal {
                return .finish(self.offeredTail?.end ?? self.accepted)
            }
        }
        self.step = nil
        return nil
    }

    private func scored(_ update: MeetingIncrementalDiarizationUpdate, accepted: Int, final: Bool) throws {
        try update.validate(after: self.offeredTail?.score ?? self.latest, accepted: accepted, retainedFrom: self.releasedThrough, final: final)
        if final { self.terminal = update; return }
        if accepted == self.livePrefix?.end {
            if self.accepted < accepted { self.livePrefix?.score = update; return }
            self.livePrefix = nil
        }
        if accepted == self.offeredTail?.end {
            if self.end == .recording { self.offeredTail?.score = update; return }
            self.offeredTail = nil
        }
        self.latest = update
    }

    private func released(_ floor: Int) { self.releasedThrough = floor }

    private func failed(_ error: any Error, during work: Work) {
        if !(error is CancellationError), case let .append(_, start) = work, start == self.livePrefix?.start {
            // A failed native call may already have advanced the model. Keep the
            // prefix for exact acknowledgement and stop buffering speaker audio.
            self.waiting = []
            self.terminalFailure = error
            return
        }
        if !(error is CancellationError), let tail = self.offeredTail {
            switch work {
            case .finish, .append(_, start: tail.start):
                // The ordinary worker must still match the original PCM before joining.
                // Do not retry a native operation that may have advanced its cursor.
                self.terminalFailure = error
                return
            default: break
            }
        }
        self.failure = error
    }
}
