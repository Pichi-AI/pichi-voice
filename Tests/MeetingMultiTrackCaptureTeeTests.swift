@preconcurrency import AVFoundation
import CoreMedia
import Foundation

private actor MultiTrackFinishBarrier {
    var entered = 0
    var waiting: [CheckedContinuation<Void, Never>] = []
    func join() async {
        entered += 1
        if entered == 2 { waiting.forEach { $0.resume() }; waiting = []; return }
        await withCheckedContinuation { waiting.append($0) }
    }
}

private final nonisolated class MultiTrackSink: MeetingMemoryAudioConsuming, @unchecked Sendable {
    let lock = NSLock()
    let barrier: MultiTrackFinishBarrier?
    let reject: Bool
    var count = 0
    var nonzeroFrames: [Int] = []
    var timelineValid = true
    var end: CMTime?
    var finishCount = 0
    init(barrier: MultiTrackFinishBarrier? = nil, reject: Bool = false) { self.barrier = barrier; self.reject = reject }
    func enqueue(_ sample: CMSampleBuffer) -> Bool {
        guard let copy = MeetingLiveSampleCopy.copy(sample), let data = copy.buffer.floatChannelData?[0] else { return false }
        return lock.withLock {
            timelineValid = timelineValid && copy.buffer.format.channelCount == 1 && copy.buffer.format.sampleRate == 16_000
            if let end { timelineValid = timelineValid && CMTimeGetSeconds(copy.pts - end) >= -0.00001 }
            for index in 0..<Int(copy.buffer.frameLength) where abs(data[index]) > 0.01 { nonzeroFrames.append(count + index) }
            count += Int(copy.buffer.frameLength)
            end = copy.pts + CMTime(value: Int64(copy.buffer.frameLength), timescale: 16_000)
            return !reject
        }
    }
    func finish() async throws { lock.withLock { finishCount += 1 }; await barrier?.join() }
    var snapshot: (Int, [Int], Bool, Int) { lock.withLock { (count, nonzeroFrames, timelineValid, finishCount) } }
    var measuredEnd: Double? { lock.withLock { end.map(CMTimeGetSeconds) } }
}

private final nonisolated class MultiTrackAdmissionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var microphoneChecks = 0
    private var microphoneLiveFrames = 0
    private var applicationLiveFrames = 0
    func admits(_ kind: MeetingAudioTrackKind) -> Bool {
        lock.withLock {
            guard kind == .microphone else { return true }
            microphoneChecks += 1
            return microphoneChecks == 1
        }
    }
    func live(_ kind: MeetingAudioTrackKind, sample: CMSampleBuffer) {
        lock.withLock {
            if kind == .microphone { microphoneLiveFrames += CMSampleBufferGetNumSamples(sample) }
            else { applicationLiveFrames += CMSampleBufferGetNumSamples(sample) }
        }
    }
    var snapshot: (Int, Int, Int) { lock.withLock { (microphoneChecks, microphoneLiveFrames, applicationLiveFrames) } }
}

/// A consumer that withholds packets inside one presentation-time interval, and can hold the
/// tee's conversion queue inside its first admission until the test releases it.
private final nonisolated class SheddingSink: MeetingMemoryAudioConsuming, @unchecked Sendable {
    private let lock = NSLock()
    private let shedInterval: Range<Double>?
    private let stall: DispatchSemaphore?
    private var stalled = false
    private var accepted = 0
    private var shed = 0
    private var lastEnd: Double?
    private var gaps: [Double] = []
    private var finishes = 0
    init(shedInterval: Range<Double>? = nil, stall: DispatchSemaphore? = nil) {
        self.shedInterval = shedInterval; self.stall = stall
    }
    func enqueue(_ sample: CMSampleBuffer) -> Bool { self.admit(sample) != .rejected }
    func admit(_ sample: CMSampleBuffer) -> MeetingMemoryAudioAdmission {
        let first = lock.withLock { () -> Bool in defer { stalled = true }; return !stalled }
        if first { stall?.wait() }
        let frames = CMSampleBufferGetNumSamples(sample)
        let start = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
        return lock.withLock {
            if let shedInterval, shedInterval.contains(start) { shed += frames; return .shed }
            if let lastEnd, start - lastEnd > 0.001 { gaps.append(start - lastEnd) }
            lastEnd = start + Double(frames) / 16_000
            accepted += frames
            return .accepted
        }
    }
    func finish() async throws { lock.withLock { finishes += 1 } }
    var hasEntered: Bool { lock.withLock { stalled } }
    var snapshot: (accepted: Int, shed: Int, gaps: [Double], finishes: Int) { lock.withLock { (accepted, shed, gaps, finishes) } }
}

private final nonisolated class CaptureEventProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var kinds: [String] = []
    func record(_ event: MeetingCaptureEvent) {
        if case let .interrupted(kind, _, _) = event { lock.withLock { kinds.append(String(describing: kind)) } }
        if case .liveAudioShed = event { lock.withLock { kinds.append("liveAudioShed") } }
    }
    var snapshot: [String] { lock.withLock { kinds } }
}

private final nonisolated class ShedTranscriptProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var windows: [(Double, Int)] = []
    private var lines: [String] = []
    private var lost = 0
    private var failures = 0
    private var completeness: [Bool] = []
    func window(_ start: Double, frames: Int) { lock.withLock { windows.append((start, frames)) } }
    func line(_ value: String) { lock.withLock { lines.append(value) } }
    func coverageLost() { lock.withLock { lost += 1 } }
    func failed() { lock.withLock { failures += 1 } }
    func checkpointed(_ batch: MeetingPCMTranscriptBatch) { lock.withLock { completeness.append(batch.isComplete) } }
    var snapshot: (windows: [(Double, Int)], lines: [String], lost: Int, failures: Int, completeness: [Bool]) {
        lock.withLock { (windows, lines, lost, failures, completeness) }
    }
}

private actor ShedStall {
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var entered = false
    func wait() async {
        self.entered = true
        if self.released { return }
        await withCheckedContinuation { self.waiter = $0 }
    }
    func release() { self.released = true; self.waiter?.resume(); self.waiter = nil }
}

extension MeetingCapturePCMTransportTests {
    private static func awaitShed(_ detail: String, _ condition: @Sendable () async -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while ProcessInfo.processInfo.systemUptime < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        try require(false, detail)
    }

    /// The streaming shape of the desktop capture: a clock-mapped source timeline under the
    /// progressive consumer. A stalled recognizer fills the budget, half a second is shed, and
    /// the transcript continues after the gap on the compact clock with a measured boundary.
    static func testStreamingConsumerShedsAndRecovers() async throws {
        let timeline = try MeetingPCMSourceTimeline(originSeconds: 100, recordingTimePolicy: .hostMonotonicV1)
        let stall = ShedStall(), probe = ShedTranscriptProbe()
        let clockID = UUID(), sourceID = UUID()
        func packet(start: Double, frames: Int) throws -> CMSampleBuffer {
            let sample = try MeetingCapturePCMConverter.sampleBuffer(buffer: pcm(frames: frames),
                presentationTime: CMTime(seconds: 100 + start, preferredTimescale: 1_000_000_000))
            let end = start + Double(frames) / 16_000
            try MeetingCaptureClockMetadata.attach(
                mapping: .init(frameCount: Int64(frames), spans: [.init(frameStart: 0, frameEnd: Double(frames),
                    hostStart: MeetingAudioClockMapping.mediaTime(100 + start), hostEnd: MeetingAudioClockMapping.mediaTime(100 + end))]),
                clockID: clockID, sourceID: sourceID, producerEpoch: 1, to: sample)
            return sample
        }
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: 0.5, maximumPendingSeconds: 1, initialPreviewSeconds: 0.25, previewIntervalSeconds: 0.25,
            sourceTimeline: timeline,
            recognize: { window, offset in
                var frames = 0
                while let update = try await window.next() { frames += update.samples.count }
                await stall.wait()
                probe.window(offset, frames: frames)
                return MeetingPCMTranscriptBatch(segments: [], speakers: [])
            }, checkpoint: { probe.checkpointed($0) },
            finalize: { MeetingPCMTranscriptBatch(segments: ["joined tail"], speakers: []) },
            diagnostic: { probe.line($0) }, liveCoverageLost: { probe.coverageLost() }, failure: { _ in probe.failed() })
        try require(consumer.admit(try packet(start: 0, frames: 8_000)) == .accepted, "The first window is admitted")
        try await awaitShed("The stalled recognizer owns the first window") { await stall.entered }
        try require(consumer.admit(try packet(start: 0.5, frames: 8_000)) == .accepted, "The exact budget is admitted")
        try require(consumer.admit(try packet(start: 1.0, frames: 4_000)) == .shed
            && consumer.admit(try packet(start: 1.25, frames: 4_000)) == .shed,
            "Audio above the budget is shed while the recognizer is stalled")
        try require(probe.snapshot.lost == 1 && probe.snapshot.failures == 0,
            "The first shed packet marks live coverage incomplete once without a failure")
        await stall.release()
        try await awaitShed("The recognizer drains both admitted windows") { probe.snapshot.windows.count == 2 }
        try require(consumer.admit(try packet(start: 1.5, frames: 8_000)) == .accepted,
            "A clock-mapped packet after the shed interval is admitted as a new measured span")
        try await consumer.finish()
        let result = probe.snapshot
        try require(result.windows.count == 3 && result.windows.map(\.0) == [0, 0.5, 1.0]
            && result.windows.map(\.1) == [8_000, 8_000, 8_000] && result.failures == 0,
            "Later audio is transcribed on the contiguous compact clock after an overflow")
        try require(timeline.hasGaps && timeline.mapEndTime(1.0) == 1.0 && timeline.mapTime(1.0) == 1.5
            && timeline.mapInterval(start: 0.75, end: 1.25) == nil,
            "The shed interval is a measured discontinuity that no word or VAD interval can cross")
        let measured = try timeline.measuredIntervals(fromSample: 0, throughSample: 24_000)
        try require(abs(measured.reduce(0) { $0 + $1.upperBound - $1.lowerBound } - 1.5) < 0.000_001
            && measured.allSatisfy { $0.upperBound <= 1.0 + 0.000_001 || $0.lowerBound >= 1.5 - 0.000_001 },
            "Exactly the half second that was shed is absent from the measured source time")
        let overload = result.lines.filter { $0.hasPrefix("overload ") }
        try require(overload.count == 2 && overload[0].contains("state=shedding")
            && overload[1].contains("state=recovered") && overload[1].contains("shedFrames=8000 shedMs=500"),
            "The gap is reported once with its exact frames and duration")
        try require(result.lost == 1 && result.completeness.last == false,
            "Coverage is reported incomplete once and the joined transcript is not labelled complete")
        print("Streaming overload: bounded shed, low-water resume, measured discontinuity, one report and incomplete coverage passed.")
    }

    /// The tee's own intake gate and its consumers both shed without ending live transcription
    /// for either source; an intake that never recovers still ends it.
    static func testCaptureTeeShedsLiveAudio() async throws {
        let originSeconds = 100.0
        let origin = AVAudioTime.hostTime(forSeconds: originSeconds)
        func input(start: Double, frames: Int) throws -> CMSampleBuffer {
            try MeetingCapturePCMConverter.sampleBuffer(buffer: pcm(frames: frames),
                presentationTime: CMTime(seconds: originSeconds + start, preferredTimescale: 1_000_000_000))
        }
        // A consumer that sheds: its packets reach neither recognition nor source activity.
        let withheld = SheddingSink(shedInterval: (originSeconds + 0.29)..<(originSeconds + 0.41))
        let other = MultiTrackSink(), live = MultiTrackAdmissionProbe(), consumerEvents = CaptureEventProbe()
        let consumerShed = try MeetingMultiTrackCaptureTee(consumers: [.microphone: withheld, .applicationAudio: other],
            originHostTime: origin, eventHandler: { consumerEvents.record($0) },
            liveAudioHandler: { kind, sample in live.live(kind, sample: sample) })
        for index in 0..<5 { consumerShed.offer(kind: .microphone, sample: try input(start: Double(index) / 10, frames: 1_600)) }
        consumerShed.offer(kind: .applicationAudio, sample: try input(start: 0.2, frames: 1_600))
        try await consumerShed.finish()
        try require(withheld.snapshot.shed > 0 && withheld.snapshot.accepted + withheld.snapshot.shed == 8_000,
            "The consumer saw every converted packet and withheld the saturated interval")
        try require(live.snapshot.1 == withheld.snapshot.accepted && live.snapshot.2 == 1_600 && other.snapshot.0 == 1_600,
            "Source activity sees exactly the PCM its consumer admitted, and the other source is unaffected")
        try require(consumerEvents.snapshot.isEmpty && withheld.snapshot.finishes == 1,
            "A consumer shed is not a tee failure: the consumer reports its own coverage")

        // A stalled conversion queue fills the two-second intake gate of one source.
        let release = DispatchSemaphore(value: 0)
        let stalled = SheddingSink(stall: release), application = MultiTrackSink(), events = CaptureEventProbe()
        let tee = try MeetingMultiTrackCaptureTee(consumers: [.microphone: stalled, .applicationAudio: application],
            originHostTime: origin, eventHandler: { events.record($0) }, liveAudioHandler: nil)
        tee.offer(kind: .microphone, sample: try input(start: 0, frames: 1_600))
        try await awaitShed("The conversion queue is held inside the first admission") { stalled.hasEntered }
        for index in 1..<25 { tee.offer(kind: .microphone, sample: try input(start: Double(index) / 10, frames: 1_600)) }
        tee.offer(kind: .applicationAudio, sample: try input(start: 2.4, frames: 1_600))
        try require(events.snapshot == ["liveAudioShed"],
            "A full intake gate reports its shed interval once and does not defer live transcription")
        release.signal()
        await tee.drainEnqueuedPackets()
        for index in 25..<27 { tee.offer(kind: .microphone, sample: try input(start: Double(index) / 10, frames: 1_600)) }
        try await tee.finish()
        try require(stalled.snapshot.accepted == 22 * 1_600 && stalled.snapshot.gaps.count == 1
            && abs(stalled.snapshot.gaps[0] - 0.5) < 0.000_1,
            "Two seconds are admitted, half a second is shed as one source gap, and later audio is admitted again")
        try require(application.snapshot.0 == 1_600 && application.snapshot.3 == 1 && stalled.snapshot.finishes == 1,
            "The other source keeps its own intake, and Stop joins both consumers")
        try require(events.snapshot == ["liveAudioShed"], "A recovered intake never ends live transcription")

        // An intake that never drains ends live transcription at its shed bound.
        let hold = DispatchSemaphore(value: 0)
        let never = SheddingSink(stall: hold), terminalEvents = CaptureEventProbe()
        let bounded = try MeetingMultiTrackCaptureTee(consumers: [.microphone: never], originHostTime: origin,
            eventHandler: { terminalEvents.record($0) }, liveAudioHandler: nil, maximumShedSeconds: 0.2)
        bounded.offer(kind: .microphone, sample: try input(start: 0, frames: 1_600))
        try await awaitShed("The bounded intake is held") { never.hasEntered }
        for index in 1..<22 { bounded.offer(kind: .microphone, sample: try input(start: Double(index) / 10, frames: 1_600)) }
        try require(terminalEvents.snapshot == ["liveAudioShed"], "Audio up to the shed bound is withheld")
        bounded.offer(kind: .microphone, sample: try input(start: 2.2, frames: 1_600))
        try require(terminalEvents.snapshot == ["liveAudioShed", "liveTranscriptionDeferred"],
            "One packet above the shed bound defers live transcription")
        hold.signal()
        do { try await bounded.finish(); try require(false, "An exhausted intake cannot complete") }
        catch MeetingMemoryAudioError.overload { }
        try require(never.snapshot.finishes == 1, "An exhausted intake still joins its consumer")
        let malformed = SheddingSink(), malformedEvents = CaptureEventProbe()
        let strict = try MeetingMultiTrackCaptureTee(consumers: [.microphone: malformed], originHostTime: origin,
            eventHandler: { malformedEvents.record($0) }, liveAudioHandler: nil)
        strict.offer(kind: .microphone, sample: try nativeSample(frames: 4_000, startFrame: 0, sampleRate: 4_000))
        do { try await strict.finish(); try require(false, "A packet outside the format contract cannot complete") }
        catch MeetingCapturePCMError.invalidBuffer { }
        try require(malformedEvents.snapshot == ["liveTranscriptionDeferred"],
            "A contract violation stays terminal and is never counted as overload")
        print("Desktop capture overload: consumer shed, intake shed, source isolation, bounded exhaustion and contract violation passed.")
    }

    static func testMultiTrackCaptureTee() async throws {
        let barrier = MultiTrackFinishBarrier()
        let microphone = MultiTrackSink(barrier: barrier), application = MultiTrackSink(barrier: barrier)
        let originSeconds = 100.0
        let origin = AVAudioTime.hostTime(forSeconds: originSeconds)
        let tee = try MeetingMultiTrackCaptureTee(consumers: [.microphone: microphone, .applicationAudio: application],
            originHostTime: origin, eventHandler: { _ in }, liveAudioHandler: nil)
        func input(start: Double, frames: Int) throws -> CMSampleBuffer {
            try MeetingCapturePCMConverter.sampleBuffer(buffer: pcm(frames: frames),
                presentationTime: CMTime(seconds: originSeconds + start, preferredTimescale: 1_000_000_000))
        }
        tee.offer(kind: .microphone, sample: try input(start: 0.25, frames: 1_600))
        tee.offer(kind: .applicationAudio, sample: try input(start: 0.5, frames: 1_600))
        tee.offer(kind: .microphone, sample: try input(start: 0.6, frames: 800))
        async let first: Void = tee.finish()
        async let second: Void = tee.finish()
        try await first; try await second
        let mic = microphone.snapshot, app = application.snapshot
        try require(mic.2 && app.2, "Independent sources preserve monotonic measured mono16k timelines")
        try require(mic.0 == 2_400 && app.0 == 1_600, "Only real source PCM is retained across initial delay and admission gaps")
        try require(mic.1.first == 0 && app.1.first == 0, "No synthetic prefix precedes actual opening speech")
        try require(mic.1.last == 2_399 && mic.3 == 1 && app.3 == 1, "Stop joins both consumers concurrently and exactly once")
        try require(abs((microphone.measuredEnd ?? 0) - 100.65) < 0.00001
            && abs((application.measuredEnd ?? 0) - 100.6) < 0.00001,
            "Different source delays and gaps retain measured common-clock presentation timestamps")
        let nativeSink = MultiTrackSink()
        let native = try MeetingMultiTrackCaptureTee(consumers: [.applicationAudio: nativeSink], originHostTime: origin,
            eventHandler: { _ in }, liveAudioHandler: nil)
        for index in 0..<10 {
            let buffer = pcm(frames: 4_800, sampleRate: 48_000, channels: 2)
            var format: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: buffer.format.streamDescription,
                layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                presentationTimeStamp: CMTime(seconds: originSeconds + Double(index) / 10, preferredTimescale: 48_000), decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
                refcon: nil, formatDescription: format, sampleCount: 4_800, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
            let owned = sample!
            CMSampleBufferSetDataBufferFromAudioBufferList(owned, blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: buffer.audioBufferList)
            CMSampleBufferSetDataReady(owned)
            native.offer(kind: .applicationAudio, sample: owned)
        }
        try await native.finish()
        try require(abs(nativeSink.snapshot.0 - 16_000) <= 1 && nativeSink.snapshot.2,
            "Native-rate stereo application source downmixes, resamples and joins its complete converter tail")
        let badSink = MultiTrackSink()
        let bad = try MeetingMultiTrackCaptureTee(consumers: [.microphone: badSink], originHostTime: origin,
            eventHandler: { _ in }, liveAudioHandler: nil)
        bad.offer(kind: .microphone, sample: try input(start: 61, frames: 10))
        bad.offer(kind: .microphone, sample: try input(start: 123, frames: 10))
        try await bad.finish()
        try require(badSink.snapshot.0 == 20 && badSink.snapshot.3 == 1,
            "A first source at 61s and another minute of source absence retain every actual frame without padding")
        let rejectedSink = MultiTrackSink(reject: true)
        let rejected = try MeetingMultiTrackCaptureTee(consumers: [.microphone: rejectedSink], originHostTime: origin,
            eventHandler: { _ in }, liveAudioHandler: nil)
        rejected.offer(kind: .microphone, sample: try input(start: 0, frames: 160))
        do { try await rejected.finish(); try require(false, "A rejected accepted source cannot complete") }
        catch MeetingCapturePCMError.transcriptionStopped { }
        try require(rejectedSink.snapshot.3 == 1, "Rejected input still joins the shared consumer")
        let revokedMicrophone = MultiTrackSink(), continuingApplication = MultiTrackSink()
        let admission = MultiTrackAdmissionProbe()
        let privacy = try MeetingMultiTrackCaptureTee(
            consumers: [.microphone: revokedMicrophone, .applicationAudio: continuingApplication], originHostTime: origin,
            eventHandler: { _ in }, liveAudioHandler: { kind, sample in admission.live(kind, sample: sample) },
            sampleAdmission: { kind, _ in admission.admits(kind) })
        privacy.offer(kind: .microphone, sample: try input(start: 0.25, frames: 1_600))
        privacy.offer(kind: .applicationAudio, sample: try input(start: 0.5, frames: 1_600))
        try await privacy.finish()
        try require(admission.snapshot.0 >= 2 && revokedMicrophone.snapshot.0 == 0 && admission.snapshot.1 == 0,
            "A revoked microphone grant is rechecked after conversion before ASR and source VAD")
        try require(continuingApplication.snapshot.0 == 1_600 && admission.snapshot.2 == 1_600,
            "Revoked microphone input never blocks the application source")
        try require(revokedMicrophone.snapshot.3 == 1 && continuingApplication.snapshot.3 == 1,
            "Privacy exclusion still joins both consumers")
        print("Desktop multi-track PCM: common clock, source gaps, opening/final speech, concurrent Stop, bounded rejection and joined cleanup passed.")
    }
}

private final nonisolated class SourceTimelineProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var windows: [(Double, Int)] = []
    private var queries: [(Double, Double)] = []
    func window(_ start: Double, frames: Int) { lock.withLock { windows.append((start, frames)) } }
    func query(_ start: Double, _ end: Double) { lock.withLock { queries.append((start, end)) } }
    var snapshot: ([(Double, Int)], [(Double, Double)]) { lock.withLock { (windows, queries) } }
}

extension MeetingCapturePCMTransportTests {
    static func testSourceTimeline() async throws {
        let timeline = try MeetingPCMSourceTimeline(originSeconds: 100)
        let firstGap = try timeline.record(sourceStartSample: 0, frameCount: 8_000, presentationTime: 161)
        try require(!firstGap && !timeline.hasGaps, "First capture starts on a measured offset without claiming earlier source loss")
        try require(try timeline.record(sourceStartSample: 8_000, frameCount: 8_000, presentationTime: 223), "A minute without source PCM is a new physical span")
        try require(timeline.retainedSpanCount == 2 && timeline.hasGaps, "Missing source packets retain scalar spans only")
        try require(timeline.mapTime(0) == 61 && timeline.mapEndTime(0.5) == 61.5
            && timeline.mapTime(0.5) == 123 && timeline.mapEndTime(1) == 123.5,
            "Shared compact boundaries have distinct physical start/end sides")
        try require(timeline.mapInterval(start: 0.25, end: 0.5)?.end == 61.5
            && timeline.mapInterval(start: 0.5, end: 0.75)?.start == 123
            && timeline.mapInterval(start: 0.25, end: 0.75) == nil,
            "A native word or VAD interval cannot cross unmeasured source time")
        do { try timeline.record(sourceStartSample: 15_999, frameCount: 1, presentationTime: 224); try require(false, "Compact input remains contiguous") }
        catch MeetingPCMSourceTimeline.Failure.nonContiguousInput { }
        let limited = try MeetingPCMSourceTimeline(originSeconds: 0, maximumSpans: 2)
        try limited.record(sourceStartSample: 0, frameCount: 160, presentationTime: 0)
        try limited.record(sourceStartSample: 160, frameCount: 160, presentationTime: 2)
        do { try limited.record(sourceStartSample: 320, frameCount: 160, presentationTime: 4); try require(false, "Pending scalar metadata has a hard budget") }
        catch MeetingPCMSourceTimeline.Failure.spanBudgetExceeded { }
        limited.discard(beforeSample: 321)
        try limited.record(sourceStartSample: 320, frameCount: 160, presentationTime: 4)
        try require(limited.retainedSpanCount == 2 && limited.mapTime(0) == nil, "Acknowledged mappings retire without deleting needed tail context")
        let continuous = try MeetingPCMSourceTimeline(originSeconds: 100)
        for second in 0..<(8 * 3_600) {
            try continuous.record(sourceStartSample: second * 16_000, frameCount: 16_000, presentationTime: Double(100 + second))
        }
        try require(continuous.retainedSpanCount == 1 && !continuous.hasGaps, "Eight hours of continuous source time coalesce to one scalar span")

        let transportTimeline = try MeetingPCMSourceTimeline(originSeconds: 100)
        let probe = SourceTimelineProbe()
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: 20, initialPreviewSeconds: 0.25, previewIntervalSeconds: 0.25,
            confidentlyNonSpeech: { start, end in probe.query(start, end); return true },
            sourceTimeline: transportTimeline,
            recognize: { window, offset in
                var frames = 0
                while let update = try await window.next() { frames += update.samples.count }
                probe.window(offset, frames: frames)
                _ = await window.confidentlyNonSpeech(start: offset, end: offset + Double(frames) / 16_000)
                return MeetingPCMTranscriptBatch(segments: [], speakers: [])
            }, checkpoint: { _ in }, failure: { _ in })
        let first = try MeetingCapturePCMConverter.sampleBuffer(buffer: pcm(frames: 8_000), presentationTime: CMTime(seconds: 161, preferredTimescale: 16_000))
        let last = try MeetingCapturePCMConverter.sampleBuffer(buffer: pcm(frames: 8_000), presentationTime: CMTime(seconds: 223, preferredTimescale: 16_000))
        try require(consumer.enqueue(first) && consumer.enqueue(last), "Actual packets separated by a minute are both accepted")
        try await consumer.finish()
        let result = probe.snapshot
        try require(result.0.count == 2 && result.0[0].0 == 0 && result.0[0].1 == 8_000
            && result.0[1].0 == 0.5 && result.0[1].1 == 8_000,
            "Source gaps seal ASR windows without adding PCM or changing compact native offsets")
        try require(result.1.count == 2 && result.1[0].0 == 61 && result.1[0].1 == 61.5
            && result.1[1].0 == 123 && result.1[1].1 == 123.5,
            "Source VAD is queried only on measured physical intervals")
        print("Source timeline: 61s first speech, minute source gaps, compact ASR boundary, native-word/VAD mapping, bounded retirement and eight-hour coalescing passed.")
    }
}
