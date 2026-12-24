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
    private var retainedFrom = 0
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
        guard !samples.isEmpty, samples.count <= Self.maximumPortion else { throw MeetingIncrementalDiarizationError.invalidInput }
        guard sourceStartSample == self.accepted else { throw MeetingIncrementalDiarizationError.nonContiguousInput }
        self.waiting.append(contentsOf: samples)
        self.accepted += samples.count
        self.startStep()
        if self.accepted - self.latest.processedThroughSample > self.maximumLag {
            // Waiting also raises the priority of the step to that of the recognizer.
            await self.joinStep()
            try self.requireOpen()
        }
        let floor = Double(self.retainedFrom) / 16_000
        return .init(activity: self.latest.activity.compactMap {
            $0.end > floor ? .init(slotIndex: $0.slotIndex, start: max(floor, $0.start), end: $0.end) : nil
        }, acceptedThroughSample: self.accepted, processedThroughSample: self.latest.processedThroughSample,
            retainedFromSample: self.retainedFrom, isFinal: false)
    }

    func finishStreaming(totalSamples: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        await self.joinStep()
        try self.requireOpen()
        try await self.releaseActivity()
        self.latest = try await self.session.finishStreaming(totalSamples: totalSamples)
        return self.latest
    }

    /// The model is busy during a step, so it learns about released activity after it.
    func discardActivity(beforeSample: Int) async throws {
        try self.requireOpen()
        guard beforeSample >= self.retainedFrom, beforeSample <= self.latest.processedThroughSample else {
            throw MeetingIncrementalDiarizationError.invalidWatermark
        }
        self.retainedFrom = beforeSample
        if self.step == nil { try await self.releaseActivity() }
    }

    func cleanupStreaming() async {
        self.closed = true
        self.step?.cancel()
        await self.step?.value
        self.waiting.removeAll(keepingCapacity: false)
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

    private func releaseActivity() async throws {
        guard self.retainedFrom > self.latest.retainedFromSample else { return }
        try await self.session.discardActivity(beforeSample: self.retainedFrom)
    }

    private func startStep() {
        guard self.step == nil else { return }
        let session = self.session
        // The model blocks its thread for a whole step, so it runs outside this actor. The
        // recognizer goes first: a speaker label can be added later, a late word is late.
        self.step = Task.detached(priority: .utility) {
            while let portion = await self.nextPortion() {
                do { try await self.scored(session.appendStreaming(portion.samples, sourceStartSample: portion.start)) }
                catch { await self.failed(error) }
            }
        }
    }

    private func nextPortion() -> (samples: [Float], start: Int)? {
        guard !self.closed, self.failure == nil, !self.waiting.isEmpty else {
            self.step = nil
            return nil
        }
        let start = self.accepted - self.waiting.count
        let portion = Array(self.waiting.prefix(Self.maximumPortion))
        self.waiting.removeFirst(portion.count)
        return (portion, start)
    }

    private func scored(_ update: MeetingIncrementalDiarizationUpdate) async throws {
        self.latest = update
        if !self.closed { try await self.releaseActivity() }
    }

    private func failed(_ error: any Error) { self.failure = error }
}
