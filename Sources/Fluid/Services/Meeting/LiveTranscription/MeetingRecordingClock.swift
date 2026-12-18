import AVFoundation
import CoreMedia
import Foundation

/// One immutable host-clock axis and ownership scope for a capture attempt. Frame positions
/// remain media coordinates; only measured host intervals determine recording time.
final nonisolated class MeetingRecordingClock: @unchecked Sendable {
    enum Failure: LocalizedError {
        case invalidTimebase, invalidPacket, retiredProducer, unprovenClock
        var errorDescription: String? { AppLocalization.text("Audio timing could not be verified.") }
    }
    let id: UUID
    let origin: CMTime
    private let lock = NSLock()
    private var epochs: [MeetingAudioTrackID: UInt64] = [:]

    init(timebase: MeetingTimebaseMetadata, id: UUID = UUID()) throws {
        guard timebase.machTimebaseNumerator > 0, timebase.machTimebaseDenominator > 0 else {
            throw Failure.invalidTimebase
        }
        let seconds = Double(timebase.startedHostTime) * Double(timebase.machTimebaseNumerator)
            / Double(timebase.machTimebaseDenominator) / 1_000_000_000
        guard seconds.isFinite, seconds >= 0 else { throw Failure.invalidTimebase }
        self.id = id
        self.origin = CMTime(seconds: seconds, preferredTimescale: 1_000_000_000)
    }

    func source(_ sourceID: MeetingAudioTrackID) -> MeetingRecordingClockContext {
        MeetingRecordingClockContext(clock: self, sourceID: sourceID)
    }

    fileprivate func reserveEpoch(sourceID: MeetingAudioTrackID) -> UInt64 {
        self.lock.withLock {
            let next = (self.epochs[sourceID] ?? 0) + 1
            self.epochs[sourceID] = next
            return next
        }
    }
}

nonisolated struct MeetingRecordingClockContext: Sendable {
    let clock: MeetingRecordingClock
    let sourceID: MeetingAudioTrackID
    var clockID: UUID { self.clock.id }
    var origin: CMTime { self.clock.origin }

    func reserveEpoch() -> UInt64 { self.clock.reserveEpoch(sourceID: self.sourceID) }

    func accepts(_ packet: MeetingCaptureClockMetadata.Packet) -> Bool {
        packet.clockID == self.clockID && packet.sourceID == self.sourceID
    }

    func mapping(frameCount: Int, start: CMTime, end: CMTime,
                 discontinuityBefore: Bool) throws -> MeetingAudioClockMapping {
        guard frameCount > 0, frameCount <= 65_536,
              start.isNumeric, end.isNumeric, end > start,
              start >= self.origin else { throw MeetingRecordingClock.Failure.invalidPacket }
        return try MeetingAudioClockMapping(frameCount: Int64(frameCount), spans: [
            MeetingAudioClockSpan(frameStart: 0, frameEnd: Double(frameCount),
                hostStart: .init(value: start.convertScale(1_000_000_000, method: .default).value,
                                 timescale: 1_000_000_000),
                hostEnd: .init(value: end.convertScale(1_000_000_000, method: .default).value,
                               timescale: 1_000_000_000),
                discontinuityBefore: discontinuityBefore)
        ]).validated(expectedFrameCount: Int64(frameCount))
    }

    /// Copies only the bounded audio block. It never retains an arbitrary native backing store.
    static func ownedCopy(_ sample: CMSampleBuffer) throws -> CMSampleBuffer {
        let frames = CMSampleBufferGetNumSamples(sample)
        guard frames > 0, frames <= 65_536, CMSampleBufferDataIsReady(sample),
              let format = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mBitsPerChannel == 32,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mSampleRate.isFinite, (8_000...192_000).contains(asbd.mSampleRate),
              (1...8).contains(asbd.mChannelsPerFrame),
              let block = CMSampleBufferGetDataBuffer(sample) else {
            throw MeetingRecordingClock.Failure.invalidPacket
        }
        let bytes = CMBlockBufferGetDataLength(block)
        guard bytes > 0, bytes <= 2 * 1024 * 1024 else { throw MeetingRecordingClock.Failure.invalidPacket }
        var copied: CMBlockBuffer?
        guard CMBlockBufferCreateContiguous(allocator: kCFAllocatorDefault, sourceBuffer: block,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: bytes, flags: kCMBlockBufferAlwaysCopyDataFlag, blockBufferOut: &copied) == noErr,
              let copied else { throw MeetingRecordingClock.Failure.invalidPacket }
        var timing = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing) == noErr else {
            throw MeetingRecordingClock.Failure.invalidPacket
        }
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: copied,
            formatDescription: format, sampleCount: frames, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil,
            sampleBufferOut: &result) == noErr, let result else { throw MeetingRecordingClock.Failure.invalidPacket }
        return result
    }

    func timedCopy(_ sample: CMSampleBuffer, mapping: MeetingAudioClockMapping,
                   producerEpoch: UInt64) throws -> CMSampleBuffer {
        if let previous = MeetingCaptureClockMetadata.read(from: sample), !self.accepts(previous) {
            throw MeetingRecordingClock.Failure.invalidPacket
        }
        let sample = try Self.ownedCopy(sample)
        let frames = CMSampleBufferGetNumSamples(sample)
        let mapping = try mapping.validated(expectedFrameCount: Int64(frames))
        guard let first = mapping.spans.first, let last = mapping.spans.last else {
            throw MeetingRecordingClock.Failure.invalidPacket
        }
        let start = CMTime(value: first.hostStart.value, timescale: first.hostStart.timescale)
        let end = CMTime(value: last.hostEnd.value, timescale: last.hostEnd.timescale)
        var timing = CMSampleTimingInfo(duration: CMTimeMultiplyByRatio(end - start, multiplier: 1,
            divisor: Int32(frames)), presentationTimeStamp: start, decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
            sampleBuffer: sample, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleBufferOut: &result) == noErr, let result else { throw MeetingRecordingClock.Failure.invalidPacket }
        try MeetingCaptureClockMetadata.attach(mapping: mapping, clockID: self.clockID,
            sourceID: self.sourceID, producerEpoch: producerEpoch, to: result)
        return result
    }
}

/// Finalizes one pending packet using the next measured acquisition anchor. Callback arrival
/// time is never an anchor. A real source gap closes the previous interval without filling it.
/// A rejected packet costs only itself: a pending predecessor keeps its projected end, and the
/// next accepted packet starts a new epoch after an explicit gap. Only a backwards stamp, which
/// leaves the predecessor's own end unproven, retires that predecessor as well.
final nonisolated class MeetingCaptureSourceClock: @unchecked Sendable {
    private struct Pending {
        let sample: CMSampleBuffer
        let nativeStart: CMTime
        let nativeEnd: CMTime
        let hostStart: CMTime
        let projectedHostEnd: CMTime
        let rate: Double
        let frames: Int
        let sourceFrameStart: Int64?
        let epoch: UInt64
        var discontinuity: Bool
    }
    let context: MeetingRecordingClockContext
    private let lock = NSLock()
    private var pending: Pending?
    private var generation: UInt64?
    private var epoch: UInt64 = 0
    private var format: MeetingPCMFormatContract?
    private var restartPending = false
    private var retired: (frames: Int, sampleRate: Double)?
    private var implausibleIntervals = 0
    private var implausibleRunSeconds = 0.0

    init(context: MeetingRecordingClockContext) { self.context = context }

    /// Audio before the pending packet was lost downstream: that packet starts after an explicit
    /// gap, and without a pending packet the next accepted one starts a new epoch.
    func restartTimeline() {
        self.lock.withLock {
            if self.pending != nil { self.pending?.discontinuity = true } else { self.restartPending = true }
        }
    }

    /// The pending packet that the last rejection retired with itself, taken once so that its
    /// producer can account for it as dropped audio.
    func takeRetired() -> (frames: Int, sampleRate: Double)? {
        self.lock.withLock {
            defer { self.retired = nil }
            return self.retired
        }
    }

    /// Contiguous packets whose host interval was implausible and became a discontinuity. The run
    /// counts their audio since the last plausible interval, so a producer can escalate a device
    /// whose timing never settles instead of splitting every packet for the whole recording.
    var implausibleTiming: (intervals: Int, runSeconds: Double) {
        self.lock.withLock { (self.implausibleIntervals, self.implausibleRunSeconds) }
    }

    private func retirePendingLocked() {
        if let prior = self.pending { self.retired = (prior.frames, prior.rate) }
        self.pending = nil
    }

    func offer(_ input: CMSampleBuffer, producerGeneration: UInt64,
               sourceClock: CMClockOrTimebase? = nil, acquisitionStart: CMTime? = nil,
               sourceFrameStart: Int64? = nil) throws -> [CMSampleBuffer] {
        try self.lock.withLock {
            do {
                return try self.offerLocked(input, producerGeneration: producerGeneration, sourceClock: sourceClock,
                                            acquisitionStart: acquisitionStart, sourceFrameStart: sourceFrameStart)
            } catch let failure as MeetingRecordingClock.Failure where failure == .retiredProducer {
                // A late callback of a replaced producer says nothing about the current timeline.
                throw failure
            } catch {
                self.restartPending = true
                throw error
            }
        }
    }

    private func offerLocked(_ input: CMSampleBuffer, producerGeneration: UInt64,
                             sourceClock: CMClockOrTimebase?, acquisitionStart: CMTime?,
                             sourceFrameStart: Int64?) throws -> [CMSampleBuffer] {
        let sample = try MeetingRecordingClockContext.ownedCopy(input)
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else {
            throw MeetingRecordingClock.Failure.invalidPacket
        }
        if let generation, producerGeneration < generation { throw MeetingRecordingClock.Failure.retiredProducer }
        let frames = CMSampleBufferGetNumSamples(sample), rate = asbd.mSampleRate
        let nativeStart = CMSampleBufferGetPresentationTimeStamp(sample)
        let nativeEnd = nativeStart + CMTime(seconds: Double(frames) / rate, preferredTimescale: 1_000_000_000)
        let hostStart = acquisitionStart ?? sourceClock.map {
            CMSyncConvertTime(nativeStart, from: $0, to: CMClockGetHostTimeClock())
        } ?? nativeStart
        var hostEnd = sourceClock.map {
            CMSyncConvertTime(nativeEnd, from: $0, to: CMClockGetHostTimeClock())
        } ?? (hostStart + CMTime(seconds: Double(frames) / rate, preferredTimescale: 1_000_000_000))
        guard hostStart.isNumeric, hostEnd.isNumeric, hostStart >= self.context.origin, hostEnd > hostStart else {
            throw MeetingRecordingClock.Failure.unprovenClock
        }
        let signalFormat = try MeetingPCMFormatContract(formatDescription: description)
        let formatChanged = self.format.map { $0 != signalFormat } ?? false
        let changed = self.restartPending || (self.generation.map { $0 != producerGeneration } ?? true)
        var continuous = self.pending != nil && !changed && !formatChanged
        if let prior = self.pending {
            if let a = prior.sourceFrameStart, let b = sourceFrameStart {
                continuous = continuous && b == a + Int64(prior.frames)
            } else {
                continuous = continuous && abs((nativeStart - prior.nativeEnd).seconds) <= 1.0 / rate + 1e-9
            }
            guard hostStart > prior.hostStart else {
                // A later packet claims to start first, so the predecessor's own end is unproven.
                self.retirePendingLocked()
                throw MeetingRecordingClock.Failure.unprovenClock
            }
            if continuous {
                let measured = (hostStart - prior.hostStart).seconds
                let nominal = Double(prior.frames) / prior.rate
                // The host anchors are represented at nanosecond scale. Apply their two
                // rounding units to the interval, rather than as a rate-dependent ratio.
                // Contiguous frames cannot prove an interval outside 2 percent of their duration:
                // the prior packet keeps its own projected end and this one starts after a gap.
                if !measured.isFinite || measured < nominal * 0.98 - 2e-9 || measured > nominal * 1.02 + 2e-9 {
                    continuous = false
                    self.implausibleIntervals += 1
                    self.implausibleRunSeconds += nominal
                } else if sourceClock == nil {
                    // Only the finite unpaired tail needs projection. Its rate comes from
                    // adjacent acquisition anchors, never accumulated nominal sample time.
                    hostEnd = hostStart + CMTime(seconds: measured / Double(prior.frames) * Double(frames),
                                                preferredTimescale: 1_000_000_000)
                }
            }
        }
        var output: [CMSampleBuffer] = []
        if continuous { self.implausibleRunSeconds = 0 }
        if let prior = self.pending {
            let end = continuous ? hostStart : min(prior.projectedHostEnd, hostStart)
            do {
                let mapping = try self.context.mapping(frameCount: prior.frames, start: prior.hostStart,
                    end: end, discontinuityBefore: prior.discontinuity)
                output.append(try self.context.timedCopy(prior.sample, mapping: mapping, producerEpoch: prior.epoch))
            } catch {
                self.retirePendingLocked()
                throw error
            }
        }
        if changed || formatChanged { self.epoch = self.context.reserveEpoch() }
        self.generation = producerGeneration; self.format = signalFormat; self.restartPending = false
        self.pending = Pending(sample: sample, nativeStart: nativeStart, nativeEnd: nativeEnd,
            hostStart: hostStart, projectedHostEnd: hostEnd, rate: rate, frames: frames,
            sourceFrameStart: sourceFrameStart, epoch: self.epoch, discontinuity: !continuous)
        return output
    }

    func finish() throws -> [CMSampleBuffer] {
        try self.lock.withLock {
            guard let prior = self.pending else { return [] }
            self.pending = nil
            let mapping = try self.context.mapping(frameCount: prior.frames, start: prior.hostStart,
                end: prior.projectedHostEnd, discontinuityBefore: prior.discontinuity)
            return [try self.context.timedCopy(prior.sample, mapping: mapping, producerEpoch: prior.epoch)]
        }
    }
}
