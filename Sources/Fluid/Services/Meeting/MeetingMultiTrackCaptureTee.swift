@preconcurrency import AVFoundation
import CoreMedia
import Foundation

/// A platform capture adapter over the existing post-writer, echo-admitted PCM boundary.
/// Each source keeps its converter and physical clock; inference remains in the shared pipeline.
/// No task is allocated per packet. Stop joins this bounded queue before concurrently closing
/// both consumers, whose shared prepared model owner cannot retire until both tracks finish.
/// A source whose intake or consumer is saturated sheds a counted interval of live audio and
/// continues: the writer already owns that audio, the other source is unaffected, and the
/// next admitted packet is a measured source boundary like the first packet after a mute.
final nonisolated class MeetingMultiTrackCaptureTee: @unchecked Sendable {
    /// One composition boundary for both microphone-only and online streaming capture. The
    /// returned owner handles converter epochs and finishes every prepared consumer together.
    @MainActor
    static func prepare(session: MeetingSession, configuration: MeetingCaptureConfiguration,
                        tracks: [MeetingAudioTrack], consumerFactory: MeetingCaptureEngine.MemoryConsumerFactory?,
                        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
                        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?,
                        privacyGate: MeetingMicrophonePrivacyGate?,
                        clockContexts: [MeetingAudioTrackKind: MeetingRecordingClockContext]) async throws -> MeetingMultiTrackCaptureTee? {
        guard configuration.effectiveSpeakerProcessingMode == .streaming else { return nil }
        guard let consumerFactory else {
            if session.audioStorageMode == .memoryOnly { throw MeetingCapturePCMError.transcriptionStopped }
            eventHandler(.interrupted(kind: .liveTranscriptionDeferred, trackID: nil,
                detail: AppLocalization.text("Audio recording continues. Live transcription will be retried later.")))
            return nil
        }
        let required: Set<MeetingAudioTrackKind> = configuration.mode.capturesComputerAudio
            ? [.microphone, .applicationAudio] : [.microphone]
        guard tracks.count == required.count, Set(tracks.map(\.kind)) == required else {
            throw MeetingCaptureError.captureStartFailed(AppLocalization.text("In-memory transcription is not available for this attempt."))
        }
        var consumers: [MeetingAudioTrackKind: any MeetingMemoryAudioConsuming] = [:]
        do {
            for track in tracks {
                try Task.checkCancellation()
                consumers[track.kind] = try await consumerFactory(session, configuration, track, eventHandler)
            }
            try Task.checkCancellation()
            return try Self(consumers: consumers, originHostTime: session.timebase.startedHostTime,
                eventHandler: eventHandler, liveAudioHandler: liveAudioHandler,
                sampleAdmission: { kind, sample in kind != .microphone || privacyGate?.permitsReleasedSample(sample) != false },
                clockContexts: clockContexts)
        } catch {
            await MeetingCaptureEngine.finishConsumers(Array(consumers.values))
            if Task.isCancelled || session.audioStorageMode == .memoryOnly { throw error }
            eventHandler(.interrupted(kind: .liveTranscriptionDeferred, trackID: nil,
                detail: AppLocalization.text("Audio recording continues. Live transcription will be retried later.")))
            return nil
        }
    }

    private final nonisolated class Track: @unchecked Sendable {
        let kind: MeetingAudioTrackKind
        let consumer: any MeetingMemoryAudioConsuming
        let gate = MeetingPCMIntakeGate(closeOnRejection: false)
        /// Guarded by the tee lock. Counts packets this intake gate could not admit.
        var shed: MeetingLiveAudioShedMeter
        var converter: MeetingCapturePCMConverter
        var expectedNativeEnd: CMTime?
        let clockContext: MeetingRecordingClockContext?
        var expectedClockEnd: MeetingMediaTime?
        var clockProducerEpoch: UInt64?
        init(kind: MeetingAudioTrackKind, consumer: any MeetingMemoryAudioConsuming,
             clockContext: MeetingRecordingClockContext?, maximumShedSeconds: Double) throws {
            self.kind = kind
            self.consumer = consumer
            self.clockContext = clockContext
            self.shed = MeetingLiveAudioShedMeter(maximumEpisodeSeconds: maximumShedSeconds)
            self.converter = try MeetingCapturePCMConverter()
        }
    }
    private let tracks: [MeetingAudioTrackKind: Track]
    private let origin: CMTime
    private let queue = DispatchQueue(label: "com.fluidvoice.meeting.streaming.capture", qos: .userInitiated)
    private let lock = NSLock()
    private let eventHandler: @Sendable (MeetingCaptureEvent) -> Void
    private let liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    private let sampleAdmission: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Bool)?
    private var accepting = true
    private var terminalError: Error?
    private var finishTask: Task<Void, Error>?

    init(consumers: [MeetingAudioTrackKind: any MeetingMemoryAudioConsuming], originHostTime: UInt64,
         eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
         liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?,
         sampleAdmission: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Bool)? = nil,
         clockContexts: [MeetingAudioTrackKind: MeetingRecordingClockContext] = [:],
         maximumShedSeconds: Double = MeetingLiveAudioShedMeter.defaultMaximumEpisodeSeconds) throws {
        self.tracks = try Dictionary(uniqueKeysWithValues: consumers.map { kind, consumer in
            (kind, try Track(kind: kind, consumer: consumer, clockContext: clockContexts[kind],
                             maximumShedSeconds: maximumShedSeconds))
        })
        self.origin = CMTime(seconds: AVAudioTime.seconds(forHostTime: originHostTime), preferredTimescale: 1_000_000_000)
        self.eventHandler = eventHandler
        self.liveAudioHandler = liveAudioHandler
        self.sampleAdmission = sampleAdmission
    }

    /// Called only after the original audio writer and microphone transcript gate admitted PCM.
    func offer(kind: MeetingAudioTrackKind, sample: CMSampleBuffer) {
        guard self.sampleAdmission?(kind, sample) != false else { return }
        var failure: Error?
        var overloadNote: String?
        var announcesCoverageLoss = false
        self.lock.withLock {
            guard self.accepting, self.terminalError == nil, let track = self.tracks[kind] else { return }
            let frames = CMSampleBufferGetNumSamples(sample)
            guard let description = CMSampleBufferGetFormatDescription(sample),
                  let format = try? MeetingPCMFormatContract(formatDescription: description),
                  MeetingPCMIntakeGate.admits(frames: frames, channels: format.channelCount, sampleRate: format.sampleRate) else {
                failure = MeetingCapturePCMError.invalidBuffer
                return
            }
            // A saturated conversion queue sheds this packet before any copy. Admission
            // resumes at the gate's low-water mark; the capture callback never waits.
            let reservation = track.shed.isShedding && !track.gate.isAtLowWater ? nil
                : track.gate.reserve(frames: frames, channels: format.channelCount, sampleRate: format.sampleRate)
            guard let reservation else {
                switch track.shed.shed(frames: frames, sampleRate: format.sampleRate) {
                case .started:
                    announcesCoverageLoss = track.shed.episodes == 1
                    overloadNote = "capture_intake overload state=shedding track=\(track.kind) episode=\(track.shed.episodes)"
                case .continued: break
                case .exhausted: failure = MeetingMemoryAudioError.overload
                }
                return
            }
            if let recovered = track.shed.resume() {
                overloadNote = "capture_intake overload state=recovered track=\(track.kind) episode=\(track.shed.episodes) \(recovered.logFields)"
            }
            guard let owned = MeetingLiveSampleCopy.copy(sample) else {
                track.gate.release(reservation)
                failure = MeetingCapturePCMError.invalidBuffer
                return
            }
            self.queue.async {
                defer { track.gate.release(reservation) }
                guard self.lock.withLock({ self.terminalError == nil }) else { return }
                do {
                    try self.deliver(owned.buffer, pts: owned.pts, clockPacket: owned.clockPacket, track: track)
                } catch { self.fail(error) }
            }
        }
        if let overloadNote { DebugLogger.shared.info(overloadNote, source: "MeetingMemoryAudio") }
        if announcesCoverageLoss { self.announceLiveCoverageLoss() }
        if let failure { self.fail(failure) }
    }

    /// The session keeps recording and transcribing, and its transcript is not labelled
    /// complete. This tee only serves recordings with saved audio, so Stop can process it.
    private func announceLiveCoverageLoss() {
        self.eventHandler(.liveAudioShed(trackID: nil,
            detail: AppLocalization.text("Transcription can be retried from the saved audio.")))
    }

    private func deliver(_ buffer: AVAudioPCMBuffer, pts: CMTime,
                         clockPacket: MeetingCaptureClockMetadata.Packet?, track: Track) throws {
        let start = CMTimeGetSeconds(pts - self.origin)
        guard start.isFinite, start >= -0.02, start <= Double(Int.max / 16_000) else {
            throw MeetingCapturePCMError.invalidPresentationTime
        }
        if let context = track.clockContext {
            // Memory packing may change without a signal-format or producer boundary.
            // Canonical mono input preserves one resampler state across those changes.
            let buffer = try MeetingCapturePCMConverter.ownedMonoCopy(of: buffer)
            guard let packet = clockPacket, context.accepts(packet),
                  let first = packet.mapping.spans.first, let last = packet.mapping.spans.last else {
                throw MeetingRecordingClock.Failure.invalidPacket
            }
            if let priorEpoch = track.clockProducerEpoch, packet.producerEpoch < priorEpoch {
                throw MeetingRecordingClock.Failure.retiredProducer
            }
            var mapping = packet.mapping
            let excludedInterval = track.expectedClockEnd.map { first.hostStart.seconds > $0.seconds + 1e-9 } ?? false
            let boundary = first.discontinuityBefore || excludedInterval
                || track.clockProducerEpoch.map({ $0 != packet.producerEpoch }) == true
            if boundary, track.clockProducerEpoch != nil {
                if let tail = try track.converter.finish() { try self.enqueue(tail, track: track) }
                track.converter = try MeetingCapturePCMConverter()
            }
            if excludedInterval { mapping.spans[0].discontinuityBefore = true }
            let mapped = MeetingCaptureClockMetadata.Packet(mapping: mapping, clockID: packet.clockID,
                sourceID: packet.sourceID, producerEpoch: packet.producerEpoch)
            track.clockProducerEpoch = packet.producerEpoch
            track.expectedClockEnd = last.hostEnd
            if let converted = try track.converter.convert(buffer, presentationTime: pts, clockPacket: mapped) {
                try self.enqueue(converted, track: track)
            }
            return
        }
        if let end = track.expectedNativeEnd {
            let gap = CMTimeGetSeconds(pts - end)
            guard gap >= -0.02 else { throw MeetingCapturePCMError.timelineDiscontinuity }
            if gap > 1.0 / 16_000 {
                if let tail = try track.converter.finish() { try self.enqueue(tail, track: track) }
                track.converter = try MeetingCapturePCMConverter()
            }
        }
        track.expectedNativeEnd = pts + CMTime(seconds: Double(buffer.frameLength) / buffer.format.sampleRate,
                                               preferredTimescale: 1_000_000_000)
        if let converted = try track.converter.convert(buffer, presentationTime: pts) { try self.enqueue(converted, track: track) }
    }

    private func enqueue(_ sample: CMSampleBuffer, track: Track) throws {
        // An earlier mute boundary may revoke PCM while the conversion queue is busy.
        // Recheck the measured output before either ASR or source VAD can consume it.
        guard self.sampleAdmission?(track.kind, sample) != false else { return }
        switch track.consumer.admit(sample) {
        case .accepted: break
        // The consumer withheld this packet from recognition and reports the episode itself.
        // Source VAD must not see it either, or pending speech could never be resolved.
        case .shed: return
        case .rejected:
            throw track.consumer.rejectionReason.map(MeetingCapturePCMError.transcriptionRejected) ?? .transcriptionStopped
        }
        // Preserve the converter's measured source PTS for both timeline mapping and VAD.
        // Source absence never creates PCM, model work or non-speech evidence.
        self.liveAudioHandler?(track.kind, sample)
    }

    /// Joins already accepted capture work without closing the source. Useful to the capture
    /// owner at bounded checkpoints and deterministic integration boundaries.
    func drainEnqueuedPackets() async {
        await withCheckedContinuation { continuation in
            self.queue.async { continuation.resume() }
        }
    }

    private func fail(_ error: Error) {
        let emit = self.lock.withLock { () -> Bool in
            guard self.terminalError == nil else { return false }
            self.terminalError = error
            self.accepting = false
            return true
        }
        guard emit else { return }
        self.eventHandler(.interrupted(kind: .liveTranscriptionDeferred, trackID: nil,
            detail: AppLocalization.text("Audio recording continues. Live transcription will be retried later.")))
        // Join both attempt-scoped consumers even if the user records for hours afterwards.
        // finish() is idempotent and closes no physical capture resource.
        Task { _ = try? await self.finish() }
    }

    /// The platform runtime must be joined before calling finish. Repeated callers join one tail.
    func finish() async throws {
        let task = self.lock.withLock { () -> Task<Void, Error> in
            if let finishTask { return finishTask }
            self.accepting = false
            // Stop can arrive while an intake gate is still above its low-water mark.
            let openSheds = self.tracks.values.compactMap { track in
                track.shed.resume().map { "capture_intake overload state=ended track=\(track.kind) episode=\(track.shed.episodes) \($0.logFields)" }
            }
            let task = Task.detached { [self] in
                for note in openSheds { DebugLogger.shared.info(note, source: "MeetingMemoryAudio") }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    self.queue.async {
                        if self.lock.withLock({ self.terminalError == nil }) {
                            do {
                                for track in self.tracks.values {
                                    if let tail = try track.converter.finish() { try self.enqueue(tail, track: track) }
                                }
                            } catch { self.fail(error) }
                        }
                        continuation.resume()
                    }
                }
                await withTaskGroup(of: Void.self) { group in
                    for track in self.tracks.values {
                        group.addTask { do { try await track.consumer.finish() } catch { self.fail(error) } }
                    }
                }
                if let error = self.lock.withLock({ self.terminalError }) { throw error }
            }
            self.finishTask = task
            return task
        }
        try await task.value
    }
}

extension MeetingCaptureEngine {
    fileprivate nonisolated static func finishConsumers(_ consumers: [any MeetingMemoryAudioConsuming]) async {
        await withTaskGroup(of: Void.self) { group in
            for consumer in consumers { group.addTask { try? await consumer.finish() } }
        }
    }
}
