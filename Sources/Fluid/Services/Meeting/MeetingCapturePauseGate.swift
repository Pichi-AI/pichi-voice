import CoreMedia
import Foundation

/// Replaces paused audio with silence of the same length. Keeping the samples flowing leaves the
/// meeting timeline, echo cancellation and capture watchdogs undisturbed by a pause.
final nonisolated class MeetingCapturePauseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var pausedSince: CMTime?
    private var finishedPauses: [CMTimeRange] = []

    func setPaused(_ paused: Bool, at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        self.lock.withLock {
            if paused {
                self.pausedSince = self.pausedSince ?? time
            } else if let start = self.pausedSince {
                // Bound the history without ever admitting a late paused packet. Only exceptionally old
                // packets between two collapsed intervals could be silenced as well.
                if self.finishedPauses.count == 1024 {
                    self.finishedPauses[0] = CMTimeRange(start: self.finishedPauses[0].start, end: self.finishedPauses[1].end)
                    self.finishedPauses.remove(at: 1)
                }
                self.finishedPauses.append(CMTimeRange(start: start, end: time))
                self.pausedSince = nil
            }
        }
    }

    func reset() {
        self.lock.withLock {
            self.pausedSince = nil
            self.finishedPauses = []
        }
    }

    /// Queues and echo cancellation can deliver paused audio after resume, so finished pauses are
    /// matched by capture time. A measured packet wholly before the pause may still be draining.
    func excludes(_ sampleBuffer: CMSampleBuffer) -> Bool {
        self.lock.withLock {
            guard self.pausedSince != nil || !self.finishedPauses.isEmpty else { return false }
            guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else { return true }
            let start: CMTime
            let end: CMTime
            if let mapping = MeetingCaptureClockMetadata.read(from: sampleBuffer)?.mapping,
               let first = mapping.spans.first, let last = mapping.spans.last {
                start = CMTime(value: first.hostStart.value, timescale: first.hostStart.timescale)
                end = CMTime(value: last.hostEnd.value, timescale: last.hostEnd.timescale)
                if let pausedSince = self.pausedSince, end > pausedSince { return true }
            } else {
                if self.pausedSince != nil { return true }
                start = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                let duration = CMSampleBufferGetDuration(sampleBuffer)
                guard start.isNumeric, start.epoch == 0, start >= .zero,
                      duration.isNumeric, duration.epoch == 0, duration > .zero else { return true }
                end = start + duration
                guard end.isNumeric, end > start else { return true }
            }
            if let last = self.finishedPauses.last, start >= last.end { return false }
            return self.finishedPauses.contains { start < $0.end && end > $0.start }
        }
    }

    /// Nil when paused audio could not be silenced; the caller must drop the sample.
    func silencingPaused(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        self.excludes(sampleBuffer) ? Self.silentCopy(of: sampleBuffer) : sampleBuffer
    }

    static func silentCopy(of source: CMSampleBuffer) -> CMSampleBuffer? {
        guard CMSampleBufferIsValid(source), CMSampleBufferDataIsReady(source),
              let sourceData = CMSampleBufferGetDataBuffer(source),
              let formatDescription = CMSampleBufferGetFormatDescription(source)
        else { return nil }
        let length = CMBlockBufferGetDataLength(sourceData)
        guard length > 0, length <= 2 * 1024 * 1024 else { return nil }
        var block: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        )
        guard blockStatus == noErr, let block,
              CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: length) == noErr
        else { return nil }

        var copy: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: CMSampleBufferGetNumSamples(source),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(source),
            packetDescriptions: nil,
            sampleBufferOut: &copy
        )
        guard status == noErr, let copy else { return nil }
        if MeetingCaptureClockMetadata.read(from: source) != nil {
            // Pichi uses the measured host interval for mute admission, live PCM and saved audio.
            do { try MeetingCaptureClockMetadata.copyExact(from: source, to: copy) }
            catch { return nil }
        }
        return copy
    }
}
