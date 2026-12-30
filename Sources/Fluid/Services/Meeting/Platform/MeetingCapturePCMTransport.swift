@preconcurrency import AVFoundation
import CoreMedia
import Foundation

/// Bounds capture callbacks before any PCM copy or asynchronous work is allocated. By default a
/// rejection closes intake and the platform adapter publishes an interruption instead of
/// silently losing audio. An owner that sheds a counted interval instead keeps the gate open
/// (`closeOnRejection: false`) and resumes at `isAtLowWater`.
final nonisolated class MeetingPCMIntakeGate: @unchecked Sendable {
    struct Reservation: Sendable {
        fileprivate let bytes: Int
        fileprivate let seconds: Double
    }

    private let lock = NSLock()
    private let maximumBytes: Int
    private let maximumSeconds: Double
    private let closeOnRejection: Bool
    private var accepting = true
    private var queuedBytes = 0
    private var queuedSeconds: Double = 0

    init(maximumBytes: Int = 2 * 1024 * 1024, maximumSeconds: Double = 2, closeOnRejection: Bool = true) {
        precondition(maximumBytes > 0 && maximumSeconds.isFinite && maximumSeconds > 0)
        self.maximumBytes = maximumBytes
        self.maximumSeconds = maximumSeconds
        self.closeOnRejection = closeOnRejection
    }

    /// The packet shape every reservation requires. A shedding owner checks it first, so a
    /// malformed packet stays a contract violation and is never counted as overload.
    static func admits(frames: Int, channels: Int, sampleRate: Double) -> Bool {
        frames > 0 && channels > 0 && channels <= 8
            && sampleRate.isFinite && sampleRate >= 8_000 && sampleRate <= 192_000
            && frames <= 65_536
    }

    func reserve(frames: Int, channels: Int, sampleRate: Double) -> Reservation? {
        self.lock.withLock {
            guard self.accepting else { return nil }
            guard Self.admits(frames: frames, channels: channels, sampleRate: sampleRate)
            else { if self.closeOnRejection { self.accepting = false }; return nil }
            let bytes = frames * channels * MemoryLayout<Float>.stride
            let seconds = Double(frames) / sampleRate
            guard bytes <= self.maximumBytes - self.queuedBytes,
                  seconds <= self.maximumSeconds - self.queuedSeconds + 0.000_001
            else { if self.closeOnRejection { self.accepting = false }; return nil }
            self.queuedBytes += bytes
            self.queuedSeconds += seconds
            return Reservation(bytes: bytes, seconds: seconds)
        }
    }

    func release(_ reservation: Reservation) {
        self.lock.withLock {
            self.queuedBytes = max(0, self.queuedBytes - reservation.bytes)
            self.queuedSeconds = max(0, self.queuedSeconds - reservation.seconds)
        }
    }

    /// Returns true only for the first close, which bounds terminal-event delivery.
    @discardableResult
    func close() -> Bool {
        self.lock.withLock {
            let wasAccepting = self.accepting
            self.accepting = false
            return wasAccepting
        }
    }

    var retainedBytes: Int { self.lock.withLock { self.queuedBytes } }

    /// Half of both limits is free again. Resuming only here keeps a saturated owner from
    /// alternating between single admitted and shed packets.
    var isAtLowWater: Bool {
        self.lock.withLock {
            self.queuedBytes <= self.maximumBytes / 2 && self.queuedSeconds <= self.maximumSeconds / 2
        }
    }
}

/// Accounting for bounded shedding of live audio by one source. The owner decides when its
/// backlog is full and when it is back at the low-water mark; this value counts what was
/// withheld from live recognition, so every episode is reported once with exact frames and
/// audio duration. An episode that withholds more than `maximumEpisodeSeconds` means the
/// consumer did not recover, and the owner ends live transcription as before.
nonisolated struct MeetingLiveAudioShedMeter: Sendable {
    struct Episode: Sendable, Equatable {
        var frames = 0
        var seconds: Double = 0
        var logFields: String { "shedFrames=\(self.frames) shedMs=\(Int((self.seconds * 1000).rounded()))" }
    }
    enum Step: Sendable, Equatable { case started, continued, exhausted(Episode) }

    /// Five minutes: the 60 second budget with a 30 second low-water mark needs the worker to
    /// finish 30 seconds of audio before admission resumes. A worker that could not do that
    /// while 300 seconds of audio arrived ran slower than a tenth of real time or made no
    /// progress, which is a failed recognizer and not a transient stall.
    static let defaultMaximumEpisodeSeconds: Double = 300

    let maximumEpisodeSeconds: Double
    private(set) var open: Episode?
    private(set) var total = Episode()
    private(set) var episodes = 0

    init(maximumEpisodeSeconds: Double = MeetingLiveAudioShedMeter.defaultMaximumEpisodeSeconds) {
        precondition(maximumEpisodeSeconds.isFinite && maximumEpisodeSeconds >= 0)
        self.maximumEpisodeSeconds = maximumEpisodeSeconds
    }

    var isShedding: Bool { self.open != nil }

    /// Counts one withheld packet. The exhausted episode stays open: its owner turns terminal.
    mutating func shed(frames: Int, sampleRate: Double) -> Step {
        let started = self.open == nil
        var episode = self.open ?? Episode()
        let seconds = Double(frames) / sampleRate
        episode.frames += frames
        episode.seconds += seconds
        self.total.frames += frames
        self.total.seconds += seconds
        if started { self.episodes += 1 }
        self.open = episode
        if episode.seconds > self.maximumEpisodeSeconds + 0.000_001 { return .exhausted(episode) }
        return started ? .started : .continued
    }

    /// Closes the open episode when admission resumes or the source ends.
    mutating func resume() -> Episode? {
        defer { self.open = nil }
        return self.open
    }
}

/// Capture timing loss uses the same episode accounting. A packet the recording clock cannot place
/// is withheld; the next published packet closes the episode, and an episode that withholds more
/// than `timingLossEpisodeSeconds` means the producer has no usable timeline and escalates.
nonisolated extension MeetingLiveAudioShedMeter {
    static let timingLossEpisodeSeconds: Double = 2

    static func timingLoss() -> Self { Self(maximumEpisodeSeconds: Self.timingLossEpisodeSeconds) }

    /// The same bound for a run of implausible clock intervals: a device whose timing never
    /// settles for that long has no usable timeline either.
    static func exceedsTimingLossEpisode(_ seconds: Double) -> Bool {
        seconds > Self.timingLossEpisodeSeconds + 0.000_001
    }

    /// A packet whose own duration cannot be read is charged 10 ms, so malformed input still
    /// exhausts the episode instead of never adding up.
    mutating func shedUntimed(frames: Int, sampleRate: Double) -> Step {
        guard frames > 0, sampleRate.isFinite, sampleRate > 0 else { return self.shed(frames: 480, sampleRate: 48_000) }
        return self.shed(frames: frames, sampleRate: sampleRate)
    }

    /// Charges one dropped packet together with anything the clock retired with it, such as a
    /// pending predecessor whose end a backwards stamp left unproven.
    mutating func shedUntimed(_ sample: CMSampleBuffer?, retired: (frames: Int, sampleRate: Double)? = nil) -> Step {
        var packets: [(frames: Int, sampleRate: Double)] = retired.map { [$0] } ?? []
        if let sample {
            let rate = CMSampleBufferGetFormatDescription(sample)
                .flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mSampleRate } ?? 0
            packets.append((CMSampleBufferGetNumSamples(sample), rate))
        }
        if packets.isEmpty { packets.append((0, 0)) }
        var step = Step.continued
        for packet in packets {
            switch self.shedUntimed(frames: packet.frames, sampleRate: packet.sampleRate) {
            case let .exhausted(episode): return .exhausted(episode)
            case .started: step = .started
            case .continued: break
            }
        }
        return step
    }
}

nonisolated enum MeetingCapturePCMError: LocalizedError, Equatable {
    case invalidBuffer
    case nonFiniteSample
    case invalidPresentationTime
    case timelineDiscontinuity
    case conversionFailed(String)
    case transcriptionStopped
    case transcriptionRejected(String)
    case sampleBufferFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .invalidBuffer: return AppLocalization.text("The microphone supplied an invalid PCM buffer.")
        case .nonFiniteSample: return AppLocalization.text("The microphone supplied a non-finite PCM sample.")
        case .invalidPresentationTime: return AppLocalization.text("The microphone supplied an invalid presentation timestamp.")
        case .timelineDiscontinuity: return AppLocalization.text("The microphone PCM timeline changed unexpectedly.")
        case let .conversionFailed(detail): return AppLocalization.format("Microphone PCM conversion failed. %@", detail)
        case .transcriptionStopped: return AppLocalization.text("In-memory transcription stopped. Completed text was preserved.")
        case .transcriptionRejected(let reason): return reason
        case let .sampleBufferFailed(status): return AppLocalization.format("Microphone sample-buffer construction failed (%d).", status)
        }
    }
}

/// Owns conversion on the adapter's serialized non-real-time queue. It creates no file and
/// produces the same CMSampleBuffer boundary consumed by the existing chunk writer/live engine.
final nonisolated class MeetingCapturePCMConverter {
    static let sampleRate: Double = 16_000
    private let targetFormat: AVAudioFormat
    private let targetSampleRate: Double
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private var origin: CMTime?
    private var expectedNativePTS: CMTime?
    private var producedFrames: Int64 = 0
    private var clockMode: Bool?
    private var clockContext: MeetingCaptureClockMetadata.Packet?
    private var clockSpans: [MeetingAudioClockSpan] = []
    private var acceptedInputFrames: Int64 = 0
    private var lastInputHostEnd: Double?

    init(targetSampleRate: Double = MeetingCapturePCMConverter.sampleRate) throws {
        guard targetSampleRate.isFinite, (8_000...192_000).contains(targetSampleRate),
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: targetSampleRate, channels: 1, interleaved: false)
        else { throw MeetingCapturePCMError.invalidBuffer }
        self.targetFormat = format
        self.targetSampleRate = targetSampleRate
    }

    /// Copy/downmix occurs inside the bounded reservation, before the system reuses its tap PCM.
    static func ownedMonoCopy(of source: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        // The channel pointers below borrow the tap's storage, even when
        // the caller passes a temporary buffer.
        defer { withExtendedLifetime(source) {} }
        let inputFormat = source.format
        let channels = Int(inputFormat.channelCount)
        let length = source.frameLength
        let frames = Int(length)
        let rate = inputFormat.sampleRate
        guard frames > 0, frames <= 65_536, channels > 0, channels <= 8,
              inputFormat.commonFormat == .pcmFormatFloat32,
              rate.isFinite, (8_000...192_000).contains(rate),
              let input = source.floatChannelData,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let copied = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length),
              let output = copied.floatChannelData?[0]
        else { throw MeetingCapturePCMError.invalidBuffer }
        copied.frameLength = length
        // Read the layout once while the tap owns the source buffer.
        let interleaved = inputFormat.isInterleaved
        for frame in 0..<frames {
            var value: Float = 0
            for channel in 0..<channels {
                let sample = interleaved
                    ? input[0][frame * channels + channel] : input[channel][frame]
                guard sample.isFinite else { throw MeetingCapturePCMError.nonFiniteSample }
                value += sample / Float(channels)
            }
            output[frame] = value
        }
        return copied
    }

    func convert(_ buffer: AVAudioPCMBuffer, presentationTime: CMTime,
                 clockPacket: MeetingCaptureClockMetadata.Packet? = nil) throws -> CMSampleBuffer? {
        guard presentationTime.isNumeric, presentationTime >= .zero else {
            throw MeetingCapturePCMError.invalidPresentationTime
        }
        guard self.clockMode.map({ $0 == (clockPacket != nil) }) ?? true else {
            throw MeetingCapturePCMError.timelineDiscontinuity
        }
        if clockPacket == nil, let expectedNativePTS,
           abs(CMTimeGetSeconds(presentationTime - expectedNativePTS)) > 0.02 {
            throw MeetingCapturePCMError.timelineDiscontinuity
        }
        self.expectedNativePTS = presentationTime + CMTime(seconds: Double(buffer.frameLength) / buffer.format.sampleRate,
                                                            preferredTimescale: 1_000_000_000)
        if self.origin == nil { self.origin = presentationTime }
        if let sourceFormat, sourceFormat != buffer.format {
            throw MeetingCapturePCMError.timelineDiscontinuity
        }
        // Matching mono PCM already has the required frame contract. Avoid a rate converter's
        // priming delay and finite short-epoch loss when no resampling is needed.
        if buffer.format == self.targetFormat {
            self.sourceFormat = buffer.format
            guard let packet = clockPacket else {
                // The microphone path without a mapped clock uses the same continuous
                // sample timeline as the converter, independent of tap delivery jitter.
                let base = self.origin ?? presentationTime
                let pts = base + CMTime(value: self.producedFrames, timescale: CMTimeScale(self.targetSampleRate.rounded()))
                let sample = try Self.sampleBuffer(buffer: buffer, presentationTime: pts, sampleRate: self.targetSampleRate)
                self.clockMode = false
                self.producedFrames += Int64(buffer.frameLength)
                self.acceptedInputFrames = self.producedFrames
                return sample
            }
            try self.appendClockPacket(packet, frames: Int64(buffer.frameLength))
            self.clockMode = true
            let mapping = try self.outputClockMapping(frames: Int64(buffer.frameLength), nativeFramesPerOutput: 1)
            guard let start = mapping.hostTime(atFrame: 0) else { throw MeetingCapturePCMError.invalidPresentationTime }
            let sample = try Self.sampleBuffer(buffer: buffer,
                presentationTime: CMTime(value: start.value, timescale: start.timescale), sampleRate: self.targetSampleRate)
            try MeetingCaptureClockMetadata.attach(mapping: mapping, clockID: packet.clockID,
                sourceID: packet.sourceID, producerEpoch: packet.producerEpoch, to: sample)
            self.producedFrames += Int64(buffer.frameLength)
            return sample
        }
        if self.converter == nil {
            guard let converter = AVAudioConverter(from: buffer.format, to: self.targetFormat) else {
                throw MeetingCapturePCMError.conversionFailed(AppLocalization.text("Unsupported source format."))
            }
            self.sourceFormat = buffer.format
            self.converter = converter
        }
        if let clockPacket { try self.appendClockPacket(clockPacket, frames: Int64(buffer.frameLength)) } else {
            self.acceptedInputFrames += Int64(buffer.frameLength)
        }
        self.clockMode = clockPacket != nil
        return try self.run(input: buffer, finishing: false)
    }

    /// Drains the converter's finite resampling tail before the strict consumer/writer is joined.
    func finish() throws -> CMSampleBuffer? {
        guard self.converter != nil else { return nil }
        return try self.run(input: nil, finishing: true)
    }

    private func run(input: AVAudioPCMBuffer?, finishing: Bool) throws -> CMSampleBuffer? {
        guard let converter = self.converter, let origin else { return nil }
        let ratio = self.targetSampleRate / (self.sourceFormat?.sampleRate ?? self.targetSampleRate)
        // The converter can keep more than a packet of a 16 or 24 kHz headset, and at the end all of it has to come
        // out. Until then it gets room for one packet: with more it keeps more, and a mute loses what it keeps.
        let expected = finishing ? ceil(Double(self.acceptedInputFrames) * ratio) - Double(self.producedFrames)
            : ceil(Double(input?.frameLength ?? 0) * ratio)
        let capacity = AVAudioFrameCount(max(0, expected)) + 512
        guard let output = AVAudioPCMBuffer(pcmFormat: self.targetFormat, frameCapacity: capacity) else {
            throw MeetingCapturePCMError.invalidBuffer
        }
        var supplied = false
        var failure: NSError?
        let status = converter.convert(to: output, error: &failure) { _, inputStatus in
            if let input, !supplied {
                supplied = true
                inputStatus.pointee = .haveData
                return input
            }
            inputStatus.pointee = finishing ? .endOfStream : .noDataNow
            return nil
        }
        guard status != .error, failure == nil else {
            throw MeetingCapturePCMError.conversionFailed(failure?.localizedDescription ?? AppLocalization.text("Unknown converter error."))
        }
        guard output.frameLength > 0 else {
            if finishing { self.clockSpans.removeAll() }
            return nil
        }
        let sample: CMSampleBuffer
        if let context = self.clockContext {
            let available = Int64(floor(Double(self.acceptedInputFrames) * ratio + 1e-7)) - self.producedFrames
            guard available > 0 else {
                if finishing { self.clockSpans.removeAll() }
                return nil
            }
            // Converter padding beyond measured input has no acquisition authority.
            output.frameLength = AVAudioFrameCount(min(Int64(output.frameLength), available))
            let mapping = try self.outputClockMapping(frames: Int64(output.frameLength), nativeFramesPerOutput: 1 / ratio)
            guard let first = mapping.hostTime(atFrame: 0) else { throw MeetingCapturePCMError.invalidPresentationTime }
            sample = try Self.sampleBuffer(buffer: output, presentationTime: CMTime(value: first.value, timescale: first.timescale),
                                           sampleRate: self.targetSampleRate)
            try MeetingCaptureClockMetadata.attach(mapping: mapping, clockID: context.clockID,
                sourceID: context.sourceID, producerEpoch: context.producerEpoch, to: sample)
        } else {
            let pts = origin + CMTime(value: self.producedFrames, timescale: CMTimeScale(self.targetSampleRate.rounded()))
            sample = try Self.sampleBuffer(buffer: output, presentationTime: pts, sampleRate: self.targetSampleRate)
        }
        self.producedFrames += Int64(output.frameLength)
        if finishing { self.clockSpans.removeAll() }
        return sample
    }

    var retainedClockSpanCount: Int { self.clockSpans.count }

    private func appendClockPacket(_ packet: MeetingCaptureClockMetadata.Packet, frames: Int64) throws {
        _ = try packet.mapping.validated(expectedFrameCount: frames)
        guard frames > 0, let first = packet.mapping.spans.first else {
            throw MeetingAudioClockMapping.Failure.invalidMapping
        }
        if let previous = self.clockContext {
            guard previous.clockID == packet.clockID, previous.sourceID == packet.sourceID,
                  previous.producerEpoch == packet.producerEpoch,
                  packet.mapping.spans.first?.discontinuityBefore != true else {
                throw MeetingCaptureClockMetadata.Failure.contextMismatch
            }
        }
        guard !packet.mapping.spans.dropFirst().contains(where: { $0.discontinuityBefore }),
              self.lastInputHostEnd.map({ abs(first.hostStart.seconds - $0) <= 1e-9 }) ?? true,
              self.clockSpans.count + packet.mapping.spans.count <= MeetingAudioClockMapping.maximumSpans,
              frames > 0, self.acceptedInputFrames <= Int64.max - frames else {
            throw MeetingAudioClockMapping.Failure.invalidMapping
        }
        for var span in packet.mapping.spans {
            span.frameStart += Double(self.acceptedInputFrames)
            span.frameEnd += Double(self.acceptedInputFrames)
            self.clockSpans.append(span)
        }
        self.clockContext = packet
        self.acceptedInputFrames += frames
        self.lastInputHostEnd = packet.mapping.spans.last?.hostEnd.seconds
    }

    private func outputClockMapping(frames: Int64, nativeFramesPerOutput: Double) throws -> MeetingAudioClockMapping {
        let lower = Double(self.producedFrames) * nativeFramesPerOutput
        let upper = Double(self.producedFrames + frames) * nativeFramesPerOutput
        var spans: [MeetingAudioClockSpan] = []
        for span in self.clockSpans {
            let start = max(lower, span.frameStart), end = min(upper, span.frameEnd)
            guard end - start > 1e-7 else { continue }
            let slope = (span.hostEnd.seconds - span.hostStart.seconds) / (span.frameEnd - span.frameStart)
            spans.append(.init(frameStart: (start - lower) / nativeFramesPerOutput,
                               frameEnd: (end - lower) / nativeFramesPerOutput,
                               hostStart: MeetingAudioClockMapping.mediaTime(span.hostStart.seconds + (start - span.frameStart) * slope),
                               hostEnd: MeetingAudioClockMapping.mediaTime(span.hostStart.seconds + (end - span.frameStart) * slope),
                               discontinuityBefore: span.discontinuityBefore && abs(start - span.frameStart) <= 1e-7))
        }
        let mapping = try MeetingAudioClockMapping(frameCount: frames, spans: spans).validated()
        self.clockSpans.removeAll { $0.frameEnd <= upper + 1e-7 }
        if let first = self.clockSpans.first, first.frameStart < upper {
            let fraction = (upper - first.frameStart) / (first.frameEnd - first.frameStart)
            self.clockSpans[0].hostStart = MeetingAudioClockMapping.mediaTime(first.hostStart.seconds
                + fraction * (first.hostEnd.seconds - first.hostStart.seconds))
            self.clockSpans[0].frameStart = upper
            self.clockSpans[0].discontinuityBefore = false
        }
        return mapping
    }

    static func sampleBuffer(buffer: AVAudioPCMBuffer, presentationTime: CMTime,
                             sampleRate: Double = MeetingCapturePCMConverter.sampleRate) throws -> CMSampleBuffer {
        let frames = Int(buffer.frameLength)
        let format = buffer.format
        guard sampleRate.isFinite, (8_000...192_000).contains(sampleRate),
              format.commonFormat == .pcmFormatFloat32, format.sampleRate == sampleRate,
              format.channelCount == 1, frames > 0, frames <= 65_536,
              presentationTime.isNumeric, presentationTime >= .zero,
              let samples = buffer.floatChannelData?[0] else { throw MeetingCapturePCMError.invalidBuffer }
        // A maximum over unsigned magnitude bits detects any NaN or infinity
        // without a branch per frame. Only the live part of the buffer is valid.
        let active = UnsafeBufferPointer(start: samples, count: frames)
        let peak = active.reduce(UInt32.zero) { max($0, $1.magnitude.bitPattern) }
        guard peak < Float.infinity.bitPattern else { throw MeetingCapturePCMError.nonFiniteSample }
        var description: CMAudioFormatDescription?
        let formatStatus = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                                        asbd: format.streamDescription,
                                                        layoutSize: 0, layout: nil,
                                                        magicCookieSize: 0, magicCookie: nil,
                                                        extensions: nil, formatDescriptionOut: &description)
        guard formatStatus == noErr, let description else { throw MeetingCapturePCMError.sampleBufferFailed(formatStatus) }
        var result: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate.rounded())),
                                        presentationTimeStamp: presentationTime, decodeTimeStamp: .invalid)
        let createStatus = CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil,
                                               dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                                               formatDescription: description, sampleCount: frames,
                                               sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                               sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &result)
        guard createStatus == noErr, let result else { throw MeetingCapturePCMError.sampleBufferFailed(createStatus) }
        let dataStatus = CMSampleBufferSetDataBufferFromAudioBufferList(result, blockBufferAllocator: kCFAllocatorDefault,
                                                                       blockBufferMemoryAllocator: kCFAllocatorDefault,
                                                                       flags: 0, bufferList: buffer.audioBufferList)
        guard dataStatus == noErr else { throw MeetingCapturePCMError.sampleBufferFailed(dataStatus) }
        let readyStatus = CMSampleBufferSetDataReady(result)
        guard readyStatus == noErr else { throw MeetingCapturePCMError.sampleBufferFailed(readyStatus) }
        return result
    }
}
