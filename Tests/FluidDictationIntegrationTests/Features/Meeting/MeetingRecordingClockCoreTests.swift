import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Model-free checks of the same frame mapping, attachment and converter used by native capture.
final class MeetingRecordingClockCoreTests: XCTestCase {
    func testCompletedNativeClockCompactionBoundsEveryOriginalBreakpointAtLargeUptime() throws {
        let origin: Int64 = 586_026_433_062_500
        func host(_ frame: Int) -> MeetingMediaTime {
            .init(value: origin + Int64((Double(frame) * 1_000_000_000 / 48_000).rounded()), timescale: 1_000_000_000)
        }
        var spans: [MeetingAudioClockSpan] = [], frame = 0, packet = 0
        while frame < 60 * 48_000 {
            let end = min(60 * 48_000, frame + (packet % 3 == 2 ? 1_024 : 512))
            spans.append(.init(frameStart: Double(frame), frameEnd: Double(end),
                hostStart: host(frame), hostEnd: host(end), discontinuityBefore: frame == 0))
            frame = end; packet += 1
        }
        let measured = MeetingAudioClockMapping(frameCount: Int64(frame), spans: spans)
        let compact = try measured.compacted()
        XCTAssertGreaterThan(measured.spans.count, 3_000)
        XCTAssertLessThanOrEqual(compact.spans.count, 2)
        XCTAssertEqual(compact.frameCount, measured.frameCount)
        XCTAssertEqual(compact.spans.first?.hostStart, measured.spans.first?.hostStart)
        XCTAssertEqual(compact.spans.last?.hostEnd, measured.spans.last?.hostEnd)
        XCTAssertEqual(compact.spans.first?.discontinuityBefore, true)
        self.assertClockCompaction(compact, preserves: measured)
        let encoded = try JSONEncoder().encode(compact)
        XCTAssertLessThan(encoded.count, 1_024)
        XCTAssertEqual(try JSONDecoder().decode(MeetingAudioClockMapping.self, from: encoded), compact)
    }

    func testClockCompactionRetainsGapsDiscontinuitiesAndMeasuredRateChanges() throws {
        func host(_ ticks: Int64) -> MeetingMediaTime { .init(value: ticks, timescale: 1_000_000_000) }
        let origin: Int64 = 586_026_000_000_000
        for (gap, boundary) in [(Int64(0), true), (Int64(1), false), (Int64(-1), false), (Int64(2), true)] {
            let measured = MeetingAudioClockMapping(frameCount: 200, spans: [
                .init(frameStart: 0, frameEnd: 100, hostStart: host(origin), hostEnd: host(origin + 1_000_000_000)),
                .init(frameStart: 100, frameEnd: 200, hostStart: host(origin + 1_000_000_000 + gap),
                      hostEnd: host(origin + 2_000_000_000 + gap), discontinuityBefore: boundary)
            ])
            XCTAssertEqual(try measured.compacted(), measured, "Neither side of a measured boundary may disappear")
        }
        var spans: [MeetingAudioClockSpan] = []
        for index in 0..<256 {
            func point(_ value: Int) -> MeetingMediaTime {
                host(origin + Int64(value) * 10_000_000 + Int64(value * value))
            }
            spans.append(.init(frameStart: Double(index * 480), frameEnd: Double((index + 1) * 480),
                hostStart: point(index), hostEnd: point(index + 1)))
        }
        let curved = MeetingAudioClockMapping(frameCount: 256 * 480, spans: spans)
        let compact = try curved.compacted()
        XCTAssertGreaterThan(compact.spans.count, 2, "Measured clock drift cannot be replaced by one nominal-rate line")
        self.assertClockCompaction(compact, preserves: curved)
    }

    func testClockCompactionPreservesOtherRationalClocksAndRejectsInvalidInput() throws {
        let measured = MeetingAudioClockMapping(frameCount: 960, spans: [
            .init(frameStart: 0, frameEnd: 480, hostStart: .init(value: 48_000, timescale: 48_000),
                  hostEnd: .init(value: 48_480, timescale: 48_000)),
            .init(frameStart: 480, frameEnd: 960, hostStart: .init(value: 48_480, timescale: 48_000),
                  hostEnd: .init(value: 48_960, timescale: 48_000))
        ])
        XCTAssertEqual(try measured.compacted(), measured)
        XCTAssertEqual(try MeetingAudioClockMapping(frameCount: 0, spans: []).compacted().spans, [])
        var invalid = measured; invalid.frameCount += 1
        XCTAssertThrowsError(try invalid.compacted())
        invalid = measured; invalid.version = 2
        XCTAssertThrowsError(try invalid.compacted())
    }

    private func assertClockCompaction(_ compact: MeetingAudioClockMapping, preserves original: MeetingAudioClockMapping,
                                       file: StaticString = #filePath, line: UInt = #line) {
        for source in original.spans {
            for (frame, time) in [(source.frameStart, source.hostStart), (source.frameEnd, source.hostEnd)] {
                guard let span = compact.spans.first(where: { frame >= $0.frameStart && frame <= $0.frameEnd }) else {
                    XCTFail("Compaction removed measured frames", file: file, line: line); continue
                }
                let localTicks = Double(span.hostEnd.value - span.hostStart.value)
                    * (frame - span.frameStart) / (span.frameEnd - span.frameStart)
                let originalTicks = Double(time.value - span.hostStart.value)
                XCTAssertLessThanOrEqual(abs(localTicks - originalTicks), 1, "Compaction exceeded one nanosecond", file: file, line: line)
            }
        }
    }

    func testNanosecondBoundaryAllowanceUsesExactTicksAtLargeHostUptime() throws {
        let endpoint: Int64 = 207_042_531_395_835
        func point(_ value: Int64) -> MeetingMediaTime { .init(value: value, timescale: 1_000_000_000) }
        let first = MeetingAudioClockMapping(frameCount: 160, spans: [.init(frameStart: 0, frameEnd: 160,
            hostStart: point(endpoint - 10_000_000), hostEnd: point(endpoint))])
        let second = MeetingAudioClockMapping(frameCount: 160, spans: [.init(frameStart: 0, frameEnd: 160,
            hostStart: point(endpoint + 1), hostEnd: point(endpoint + 10_000_001))])
        XCTAssertNoThrow(try first.appending(second).validated())
        let timeline = try MeetingPCMSourceTimeline(originSeconds: 207_041.139, recordingTimePolicy: .hostMonotonicV1)
        XCTAssertFalse(try timeline.record(sourceStartSample: 0, frameCount: 160,
            presentationTime: first.spans[0].hostStart.seconds, clockMapping: first))
        XCTAssertFalse(try timeline.record(sourceStartSample: 160, frameCount: 160,
            presentationTime: second.spans[0].hostStart.seconds, clockMapping: second))
        XCTAssertFalse(timeline.hasGaps)
        XCTAssertFalse(MeetingAudioClockMapping.isOrderedBoundary(from: point(endpoint), to: point(endpoint + 2), discontinuityBefore: false))
        XCTAssertTrue(MeetingAudioClockMapping.isOrderedBoundary(from: point(endpoint), to: point(endpoint + 2), discontinuityBefore: true))
        XCTAssertFalse(MeetingAudioClockMapping.isOrderedBoundary(from: point(endpoint), to: point(endpoint - 2), discontinuityBefore: true))
    }
    func testSmallNativePacketResamplingRetainsProtectedHistoryWithoutExhaustingScalarBudget() throws {
        let base = 203_316.843104167
        let timeline = try MeetingPCMSourceTimeline(originSeconds: base - 1, recordingTimePolicy: .hostMonotonicV1)
        let converter = try MeetingCapturePCMConverter()
        let input = try pcm(rate: 48_000, frames: 512)
        var outputFrames = 0, maximumHistory = 0
        func host(_ index: Int) -> Double {
            let ideal = base + Double(index * 512) / 48_000 * 0.999995
            return CMClockMakeHostTimeFromSystemUnits(AVAudioTime.hostTime(forSeconds: ideal)).seconds
        }
        func consume(_ sample: CMSampleBuffer?) throws {
            guard let sample else { return }
            let proof = try XCTUnwrap(MeetingCaptureClockMetadata.read(from: sample))
            XCTAssertFalse(try timeline.record(sourceStartSample: outputFrames,
                frameCount: CMSampleBufferGetNumSamples(sample),
                presentationTime: CMSampleBufferGetPresentationTimeStamp(sample).seconds, clockMapping: proof.mapping))
            outputFrames += CMSampleBufferGetNumSamples(sample)
            timeline.discard(beforeSample: max(0, outputFrames - 47 * 16_000))
            maximumHistory = max(maximumHistory, timeline.retainedSpanCount)
        }
        for index in 0..<12_000 {
            try consume(converter.convert(input,
                presentationTime: CMTime(seconds: host(index), preferredTimescale: 1_000_000_000),
                clockPacket: packet(mapping(frames: 512, start: host(index), end: host(index + 1), boundary: index == 0))))
        }
        try consume(converter.finish())
        XCTAssertEqual(outputFrames, 12_000 * 512 / 3)
        XCTAssertGreaterThan(maximumHistory, 8_192, "This cadence must exercise the old failing history bound")
        XCTAssertLessThan(maximumHistory, 20_000, "Retirement keeps history bounded across repeated protected windows")
        XCTAssertLessThan(timeline.retainedSpanCount, MeetingPCMSourceTimeline.maximumRetainedSpans)
        XCTAssertFalse(timeline.hasGaps)
        XCTAssertEqual(try XCTUnwrap(timeline.mapEndTime(Double(outputFrames) / 16_000)), host(12_000) - (base - 1), accuracy: 2e-9)
    }
    func testOptInCapturedClockMetadataReplayWithSyntheticPCM() throws {
        guard let path = ProcessInfo.processInfo.environment["PICHI_CLOCK_REPLAY_SESSION_FILE"] else {
            throw XCTSkip("Set PICHI_CLOCK_REPLAY_SESSION_FILE to replay capture timing with synthetic PCM")
        }
        let session = try JSONDecoder().decode(MeetingSession.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let track = try XCTUnwrap(session.audioTracks.first { $0.kind == .microphone })
        let originalMapping = try XCTUnwrap(track.chunks.first?.clockMapping).validated()
        let mapping = try originalMapping.compacted()
        self.assertClockCompaction(mapping, preserves: originalMapping)
        // Replay the persisted compact clock through the real converter and source timeline.
        // Only timing metadata is read; all PCM below is generated synthetic silence.
        let base = session.timebase
        let origin = Double(base.startedHostTime) * Double(base.machTimebaseNumerator)
            / Double(base.machTimebaseDenominator) / 1_000_000_000
        let timeline = try MeetingPCMSourceTimeline(originSeconds: origin, recordingTimePolicy: .hostMonotonicV1)
        let converter = try MeetingCapturePCMConverter()
        let clockID = UUID(), sourceID = UUID()
        var outputFrames = 0, nativeCursor = 0
        func consume(_ buffer: CMSampleBuffer?) throws {
            guard let buffer else { return }
            let packet = try XCTUnwrap(MeetingCaptureClockMetadata.read(from: buffer))
            try timeline.record(sourceStartSample: outputFrames, frameCount: CMSampleBufferGetNumSamples(buffer),
                presentationTime: CMSampleBufferGetPresentationTimeStamp(buffer).seconds, clockMapping: packet.mapping)
            outputFrames += CMSampleBufferGetNumSamples(buffer)
            timeline.discard(beforeSample: max(0, outputFrames - 47 * 16_000))
        }
        do {
            while nativeCursor < Int(mapping.frameCount) {
                let count = min(512, Int(mapping.frameCount) - nativeCursor)
                let slice = try mapping.sliced(frames: Double(nativeCursor)..<Double(nativeCursor + count))
                let start = try XCTUnwrap(slice.spans.first).hostStart
                try consume(converter.convert(pcm(rate: 48_000, frames: AVAudioFrameCount(count)),
                    presentationTime: CMTime(value: start.value, timescale: start.timescale),
                    clockPacket: .init(mapping: slice, clockID: clockID, sourceID: sourceID, producerEpoch: 1)))
                nativeCursor += count
            }
            try consume(converter.finish())
        } catch {
            XCTFail("Timing replay failure \(error); nativeCursor=\(nativeCursor), outputFrames=\(outputFrames), retainedSpans=\(timeline.retainedSpanCount)")
            throw error
        }
        XCTAssertEqual(outputFrames, Int(mapping.frameCount) / 3)
    }
    private let clockID = UUID(), sourceID = UUID()
    private func time(_ seconds: Double) -> MeetingMediaTime { MeetingAudioClockMapping.mediaTime(seconds) }
    private func mapping(frames: Int64, start: Double, end: Double, boundary: Bool = false) -> MeetingAudioClockMapping {
        .init(frameCount: frames, spans: [.init(frameStart: 0, frameEnd: Double(frames),
            hostStart: time(start), hostEnd: time(end), discontinuityBefore: boundary)])
    }
    private func packet(_ mapping: MeetingAudioClockMapping, source: UUID? = nil,
                        epoch: UInt64 = 0) -> MeetingCaptureClockMetadata.Packet {
        .init(mapping: mapping, clockID: clockID, sourceID: source ?? sourceID, producerEpoch: epoch)
    }
    func testTapCopyPreservesFrameAndChannelOrderAndRejectsNonFiniteTails() throws {
        for count in [1, 2, 3, 8] {
            for interleaved in [false, true] {
                let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(count)))
                let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: interleaved, channelLayout: layout)
                let source = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
                source.frameLength = 341
                let data = try XCTUnwrap(source.floatChannelData)
                let frames = Int(source.frameLength)
                var expected = [Float](repeating: 0, count: frames)
                for frame in 0..<frames {
                    for channel in 0..<count {
                        let sample = Float(frame * 9 + channel - 128) / 4096
                        data[interleaved ? 0 : channel][interleaved ? frame * count + channel : frame] = sample
                        expected[frame] += sample / Float(count)
                    }
                }
                let copy = try MeetingCapturePCMConverter.ownedMonoCopy(of: source)
                XCTAssertEqual(copy.format.channelCount, 1)
                XCTAssertEqual(copy.format.sampleRate, format.sampleRate)
                XCTAssertFalse(copy.format.isInterleaved)
                XCTAssertEqual(copy.frameLength, source.frameLength)
                let tail = data[interleaved ? 0 : count - 1].advanced(by: frames * (interleaved ? count : 1) - 1)
                for bad in [Float.nan, .infinity, -.infinity] {
                    tail.pointee = bad
                    XCTAssertThrowsError(try MeetingCapturePCMConverter.ownedMonoCopy(of: source)) {
                        XCTAssertEqual($0 as? MeetingCapturePCMError, .nonFiniteSample)
                    }
                }
                let mono = try XCTUnwrap(copy.floatChannelData)
                XCTAssertEqual((0..<frames).map { mono[0][$0].bitPattern }, expected.map(\.bitPattern))
            }
        }
    }

    func testMatchingMonoPacketsWithoutMappedClockHaveNoDelayedTailOrDeliveryJitter() throws {
        for rate: Int32 in [16_000, 48_000] {
            let converter = try MeetingCapturePCMConverter(targetSampleRate: Double(rate))
            let origin = CMTime(value: 13, timescale: 1)
            var offset: Int64 = 0
            for frames: AVAudioFrameCount in [8_000, 341, 1] {
                let input = try pcm(rate: Double(rate), frames: frames)
                let expected = origin + CMTime(value: offset, timescale: rate)
                let delivered = offset == 0 ? expected : expected + CMTime(value: 3, timescale: 1_000)
                let output = try XCTUnwrap(converter.convert(input, presentationTime: delivered))
                XCTAssertEqual(CMSampleBufferGetNumSamples(output), Int(frames))
                XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(output), expected)
                XCTAssertNil(MeetingCaptureClockMetadata.read(from: output))
                offset += Int64(frames)
            }
            XCTAssertNil(try converter.finish())
            let late = try pcm(rate: Double(rate), frames: 341)
            XCTAssertThrowsError(try converter.convert(late, presentationTime: origin + CMTime(value: 1, timescale: 1))) {
                XCTAssertEqual($0 as? MeetingCapturePCMError, .timelineDiscontinuity)
            }
        }
    }

    func testSampleBufferRejectsInvalidTailAndOwnsOnlyTheActiveFrames() throws {
        let buffer = try pcm(rate: 16_000, frames: 1024)
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        let pts = CMTime(value: 7, timescale: 16_000)
        buffer.frameLength = 341
        samples[341] = .nan
        for value in [Float.nan, Float(bitPattern: 0xff80_0001), .infinity, -.infinity] {
            samples[340] = value
            XCTAssertThrowsError(try MeetingCapturePCMConverter.sampleBuffer(buffer: buffer, presentationTime: pts)) {
                XCTAssertEqual($0 as? MeetingCapturePCMError, .nonFiniteSample)
            }
        }
        samples[340] = -.greatestFiniteMagnitude
        let sample = try MeetingCapturePCMConverter.sampleBuffer(buffer: buffer, presentationTime: pts)
        XCTAssertEqual(CMSampleBufferGetNumSamples(sample), 341)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample), pts)
        samples[340] = 0
        let data = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
        var last: Float = 0
        let size = MemoryLayout<Float>.size
        XCTAssertEqual(CMBlockBufferCopyDataBytes(data, atOffset: 340 * size, dataLength: size, destination: &last), noErr)
        XCTAssertEqual(last, -.greatestFiniteMagnitude)
    }

    private func pcm(rate: Double, frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        pcm.frameLength = frames
        try XCTUnwrap(pcm.floatChannelData?[0]).initialize(repeating: 0.25, count: Int(frames))
        return pcm
    }
    private func sample(rate: Double = 16_000, frames: AVAudioFrameCount = 160,
                        at seconds: Double = 1_000) throws -> CMSampleBuffer {
        try MeetingCapturePCMConverter.sampleBuffer(buffer: pcm(rate: rate, frames: frames),
            presentationTime: CMTime(seconds: seconds, preferredTimescale: 1_000_000_000), sampleRate: rate)
    }

    private final nonisolated class ActivityEvidence: @unchecked Sendable {
        private let lock = NSLock()
        private var resets = 0
        private var values: [(Double, Double, MeetingSpeechActivity)] = []
        func reset() { lock.withLock { resets += 1 } }
        func append(_ start: Double, _ end: Double, _ activity: MeetingSpeechActivity) {
            lock.withLock { values.append((start, end, activity)) }
        }
        var snapshot: (Int, [(Double, Double, MeetingSpeechActivity)]) { lock.withLock { (resets, values) } }
    }
    private nonisolated struct QuietModel: MeetingSpeechActivityFrameModel {
        let evidence: ActivityEvidence
        mutating func probability(samples: [Float], reset: Bool) throws -> Float {
            if reset { evidence.reset() }
            return 0.01
        }
    }

    private nonisolated struct HeldQuietModel: MeetingSpeechActivityFrameModel {
        let began: XCTestExpectation
        let release: DispatchSemaphore
        var calls = 0
        mutating func probability(samples: [Float], reset: Bool) throws -> Float {
            self.calls += 1
            if self.calls == 3 {
                self.began.fulfill()
                guard self.release.wait(timeout: .now() + 3) == .success else { throw CancellationError() }
            }
            return 0.01
        }
    }

    func testSourceEndStillWaitsForTheLastAdmittedActivityPrediction() async throws {
        let began = expectation(description: "The last prediction has taken its input")
        let release = DispatchSemaphore(value: 0)
        let worker = MeetingCaptureSpeechActivityWorker(
            factory: { HeldQuietModel(began: began, release: release) },
            clock: { 0 },
            publish: { _, _, _ in }
        )
        for index in 0..<3 {
            let start = Double(index) * 0.256
            worker.offer(try sample(frames: 4096, at: start), start: start)
        }
        await fulfillment(of: [began], timeout: 3)
        worker.finishInput()
        XCTAssertTrue(worker.mayAwaitTailForTesting(start: 0.256, end: 0.768))
        release.signal()
        await worker.drainForTesting()
        let scored = await worker.awaitConfidentNonSpeech(start: 0.256, end: 0.768)
        XCTAssertTrue(scored, "The queue is empty but the last prediction still owns a full frame")
        worker.stop()
        await worker.join()
    }

    func testStopEndsAPartialActivityWaitButNeverTurnsTheTailIntoSilence() async throws {
        let evidence = ActivityEvidence()
        let capture = MeetingPendingSpeechCapture(
            originBox: MeetingLiveOriginBox(),
            activityModel: { QuietModel(evidence: evidence) },
            activitySources: [.you, .them],
            onUpdate: { _ in }
        )
        let gate = MeetingTrackConfidentNonSpeechQuery(capture: capture)
        let sample = try self.sample(frames: 9_600, at: 0)
        let started = expectation(description: "The quiet prefix has been delivered")
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: 2,
            initialPreviewSeconds: 0.5,
            previewIntervalSeconds: 0.5,
            confidentlyNonSpeech: { await gate(.microphone, $0, $1) },
            endActivityInput: { gate.finishInput(for: .microphone) },
            recognize: { window, _ in
                let update = try await window.next()
                XCTAssertEqual(update?.samples.count, 9_600)
                started.fulfill()
                let quiet = await window.confidentlyNonSpeech(start: 0.256, end: 0.6)
                XCTAssertFalse(quiet, "Unscored audio must go through the recognizer")
                let last = try await window.next()
                XCTAssertEqual(last?.endsRecording, true)
                return .init(segments: [])
            },
            checkpoint: { _ in },
            failure: { _ in XCTFail("Unexpected PCM failure") }
        )
        for kind in [MeetingAudioTrackKind.microphone, .applicationAudio] {
            capture.offer(kind: kind, sampleBuffer: sample)
        }
        let microphone = try XCTUnwrap(capture.activityWorkerForTesting(.you))
        let computer = try XCTUnwrap(capture.activityWorkerForTesting(.them))
        await microphone.drainForTesting()
        await computer.drainForTesting()
        XCTAssertTrue(microphone.mayAwaitTailForTesting(start: 0.256, end: 0.6))
        XCTAssertTrue(capture.confidentlyNonSpeech(start: 0.256, end: 0.512))
        XCTAssertTrue(consumer.enqueue(sample))
        await fulfillment(of: [started], timeout: 3)
        try await consumer.finish()
        XCTAssertFalse(microphone.mayAwaitTailForTesting(start: 0.256, end: 0.6))
        XCTAssertTrue(computer.mayAwaitTailForTesting(start: 0.256, end: 0.6))
        let known = await gate(.microphone, 0.256, 0.512)
        let incomplete = await gate(.microphone, 0.256, 0.6)
        XCTAssertTrue(known)
        XCTAssertFalse(incomplete)
        capture.offer(kind: .applicationAudio, sampleBuffer: try self.sample(frames: 2_688, at: 0.6))
        await computer.drainForTesting()
        let otherQuiet = await gate(.applicationAudio, 0.256, 0.768)
        XCTAssertTrue(otherQuiet, "Ending microphone input cannot close the other source")
        await capture.stopAndWait()
        let closed = await gate(.microphone, 0.256, 0.512)
        XCTAssertFalse(closed)
    }

    func testSpeechActivityUsesMappedFrameEndsWithoutResettingForDriftOrScoringMuteGaps() async throws {
        let evidence = ActivityEvidence()
        let worker = MeetingCaptureSpeechActivityWorker(factory: { QuietModel(evidence: evidence) }, clock: { 0 }) {
            evidence.append($0, $1, $2)
        }
        let context = try MeetingRecordingClock(timebase: .init(startedHostTime: 1_000_000_000_000,
            machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)).source(UUID())
        for index in 0..<8 {
            let gap = index >= 6 ? 0.1 : 0
            let start = 2 + Double(index) * 0.256 * 1.0003 + gap
            let end = 2 + Double(index + 1) * 0.256 * 1.0003 + gap
            let mapping = try context.mapping(frameCount: 4096,
                start: CMTime(seconds: 1_000 + start, preferredTimescale: 1_000_000_000),
                end: CMTime(seconds: 1_000 + end, preferredTimescale: 1_000_000_000), discontinuityBefore: index == 0 || index == 6)
            let packet = try context.timedCopy(sample(frames: 4096, at: 1_000 + start), mapping: mapping,
                producerEpoch: index < 6 ? 1 : 2)
            worker.offer(packet, start: start)
            await worker.drainForTesting()
        }
        let snapshot = evidence.snapshot
        XCTAssertEqual(snapshot.0, 2, "Only a true source boundary resets recurrent state")
        XCTAssertEqual(snapshot.1.count, 8)
        XCTAssertEqual(snapshot.1[5].1, 2 + 6 * 0.256 * 1.0003, accuracy: 2e-9)
        XCTAssertEqual(snapshot.1[6].0, 2 + 6 * 0.256 * 1.0003 + 0.1, accuracy: 2e-9)
        XCTAssertTrue(worker.confidentlyNonSpeech(start: snapshot.1[7].0, end: snapshot.1[7].1))
        XCTAssertFalse(worker.confidentlyNonSpeech(start: snapshot.1[5].0, end: snapshot.1[7].1))
        worker.stop(); await worker.join()
    }

    func testSourceClockCalibratesAdjacentAcquisitionAnchorsAndFiniteTailWithoutRetaggingNativeTime() throws {
        let clock = try MeetingRecordingClock(timebase: .init(startedHostTime: 1_000_000_000_000,
            machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil,
            recordingTimePolicy: .hostMonotonicV1))
        let context = clock.source(UUID())
        let source = MeetingCaptureSourceClock(context: context)
        let first = try sample(rate: 48_000, frames: 480, at: 0)
        let second = try sample(rate: 48_000, frames: 480, at: 0.01)
        XCTAssertTrue(try source.offer(first, producerGeneration: 1,
            acquisitionStart: CMTime(seconds: 1_000.1, preferredTimescale: 1_000_000_000), sourceFrameStart: 0).isEmpty)
        let output = try source.offer(second, producerGeneration: 1,
            acquisitionStart: CMTime(seconds: 1_000.110003, preferredTimescale: 1_000_000_000), sourceFrameStart: 480)
        let measured = try XCTUnwrap(MeetingCaptureClockMetadata.read(from: XCTUnwrap(output.first)))
        XCTAssertEqual(measured.mapping.spans.first?.hostStart.seconds ?? 0, 1_000.1, accuracy: 1e-9)
        XCTAssertEqual(measured.mapping.spans.last?.hostEnd.seconds ?? 0, 1_000.110003, accuracy: 1e-9)
        let tail = try XCTUnwrap(source.finish().first)
        let tailMap = try XCTUnwrap(MeetingCaptureClockMetadata.read(from: tail)).mapping
        XCTAssertEqual(tailMap.spans.last?.hostEnd.seconds ?? 0, 1_000.120006, accuracy: 2e-9)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(first), .zero, "The source-owned packet remains unchanged")
        XCTAssertNil(MeetingCaptureClockMetadata.read(from: first))
        let copy = try context.timedCopy(tail, mapping: tailMap, producerEpoch: measured.producerEpoch)
        XCTAssertEqual(MeetingCaptureClockMetadata.read(from: copy)?.mapping, tailMap)
        let foreign = try MeetingRecordingClock(timebase: .init(startedHostTime: 0,
            machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)).source(context.sourceID)
        XCTAssertThrowsError(try foreign.timedCopy(tail, mapping: tailMap, producerEpoch: 1))
    }

    func testContinuousNativeFramesCannotClaimAnImplausibleHostInterval() throws {
        let clock = try MeetingRecordingClock(timebase: .init(startedHostTime: 0,
            machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        let source = MeetingCaptureSourceClock(context: clock.source(UUID()))
        _ = try source.offer(sample(at: 0), producerGeneration: 1,
            acquisitionStart: CMTime(seconds: 100, preferredTimescale: 1_000), sourceFrameStart: 0)
        // Ten milliseconds of PCM cannot authorize five seconds of speech or silence evidence. The
        // packet keeps its own duration and the next one starts a new segment after an explicit gap.
        let closed = try XCTUnwrap(source.offer(sample(at: 0.01), producerGeneration: 1,
            acquisitionStart: CMTime(seconds: 105, preferredTimescale: 1_000), sourceFrameStart: 160).first)
        let closedSpan = try XCTUnwrap(MeetingCaptureClockMetadata.read(from: closed)?.mapping.spans.last)
        XCTAssertEqual(closedSpan.hostEnd.seconds, 100.01, accuracy: 1e-9)
        let next = try XCTUnwrap(source.finish().first)
        let nextSpan = try XCTUnwrap(MeetingCaptureClockMetadata.read(from: next)?.mapping.spans.first)
        XCTAssertEqual(nextSpan.hostStart.seconds, 105, accuracy: 1e-9)
        XCTAssertTrue(nextSpan.discontinuityBefore)
    }

    func testNinetyMinuteIndependentSourcesMapOneHostAxisWithoutFalseBoundariesOrUnboundedHistory() throws {
        for (delay, drift) in [(0.3, -5e-6), (2.1, 7e-6)] {
            let timeline = try MeetingPCMSourceTimeline(originSeconds: 1_000, maximumSpans: 128)
            func host(_ index: Int) -> Double {
                1_000 + delay + Double(index) * 0.1 * (1 + drift) + sin(Double(index) * 0.17) * 0.0004
            }
            for index in 0..<54_000 {
                let current = mapping(frames: 1_600, start: host(index), end: host(index + 1))
                XCTAssertFalse(try timeline.record(sourceStartSample: index * 1_600, frameCount: 1_600,
                    presentationTime: host(index), clockMapping: current))
                if index > 0 {
                    XCTAssertNotNil(timeline.mapInterval(start: Double(index) * 0.1 - 0.05,
                        end: Double(index) * 0.1 + 0.05), "Calibration boundaries are not missing audio")
                }
                if index % 25 == 0 { timeline.discard(beforeSample: max(0, (index - 30) * 1_600)) }
                XCTAssertLessThanOrEqual(timeline.retainedSpanCount, 60)
            }
            XCTAssertFalse(timeline.hasGaps)
            XCTAssertEqual(try XCTUnwrap(timeline.mapEndTime(5_400)), host(54_000) - 1_000, accuracy: 2e-9)
        }
    }

    func testLegacyResidualsKeepNominalCoalescingAndOriginalSpanBudget() throws {
        let timeline = try MeetingPCMSourceTimeline(originSeconds: 100, maximumSpans: 1)
        XCTAssertFalse(try timeline.record(sourceStartSample: 0, frameCount: 16_000, presentationTime: 100))
        XCTAssertFalse(try timeline.record(sourceStartSample: 16_000, frameCount: 16_000, presentationTime: 101.000020))
        XCTAssertEqual(timeline.retainedSpanCount, 1)
        XCTAssertEqual(try XCTUnwrap(timeline.mapEndTime(2)), 2, accuracy: 1e-9)
    }

    func testExplicitGapPreservesBothBoundarySidesAndRejectsCrossGapQuery() throws {
        let timeline = try MeetingPCMSourceTimeline(originSeconds: 1_000)
        XCTAssertFalse(try timeline.record(sourceStartSample: 0, frameCount: 1_600, presentationTime: 1_001,
            clockMapping: mapping(frames: 1_600, start: 1_001, end: 1_001.1)))
        XCTAssertThrowsError(try timeline.record(sourceStartSample: 1_600, frameCount: 1_600, presentationTime: 1_003.5,
            clockMapping: mapping(frames: 1_600, start: 1_003.5, end: 1_003.6)), "Cross-packet gaps require an explicit source boundary")
        XCTAssertTrue(try timeline.record(sourceStartSample: 1_600, frameCount: 1_600, presentationTime: 1_003.5,
            clockMapping: mapping(frames: 1_600, start: 1_003.5, end: 1_003.6, boundary: true)))
        XCTAssertEqual(try XCTUnwrap(timeline.mapTime(0.1)), 3.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(timeline.mapEndTime(0.1)), 1.1, accuracy: 1e-9)
        XCTAssertNil(timeline.mapInterval(start: 0.05, end: 0.15))
        let measured = try timeline.measuredIntervals(fromSample: 800, throughSample: 2_400)
        XCTAssertEqual(measured.count, 2)
        XCTAssertEqual(measured[0].lowerBound, 1.05, accuracy: 1e-9)
        XCTAssertEqual(measured[0].upperBound, 1.1, accuracy: 1e-9)
        XCTAssertEqual(measured[1].lowerBound, 3.5, accuracy: 1e-9)
        XCTAssertEqual(measured[1].upperBound, 3.55, accuracy: 1e-9)
    }

    func testMappingValidationSliceAppendAndInversePreserveFractionalAndGapEvidence() throws {
        let first = mapping(frames: 100, start: 1_000, end: 1_000.1)
        let second = mapping(frames: 100, start: 1_002, end: 1_002.1, boundary: true)
        let combined = try first.appending(second)
        XCTAssertEqual(combined.frameCount, 200)
        XCTAssertEqual(combined.spans.count, 2)
        XCTAssertEqual(try XCTUnwrap(combined.hostTime(atFrame: 100)), time(1_002))
        XCTAssertEqual(try XCTUnwrap(combined.hostTime(atFrame: 100, side: .end)), time(1_000.1))
        XCTAssertNil(combined.frame(atHostTime: time(1_001)))
        XCTAssertEqual(try XCTUnwrap(combined.frame(atHostTime: time(1_002.05))), 150, accuracy: 1e-6)
        let slice = try combined.sliced(frames: 50.5..<150.5, outputFrameCount: 80)
        XCTAssertEqual(slice.frameCount, 80)
        XCTAssertEqual(slice.spans.count, 2)
        XCTAssertTrue(slice.spans[1].discontinuityBefore)
        XCTAssertEqual(try XCTUnwrap(slice.hostTime(atFrame: 0)).seconds, 1_000.0505, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(slice.hostTime(atFrame: 80)).seconds, 1_002.0505, accuracy: 1e-9)
        var unflaggedGap = combined; unflaggedGap.spans[1].discontinuityBefore = false
        XCTAssertThrowsError(try unflaggedGap.validated(), "Unknown host time cannot be blessed by an omitted boundary flag")
        XCTAssertThrowsError(try first.appending(mapping(frames: 100, start: 1_002, end: 1_002.1)))
        XCTAssertThrowsError(try first.validated(expectedFrameCount: 99))
        var corrupt = first; corrupt.spans[0].frameEnd = .nan
        XCTAssertThrowsError(try corrupt.validated())
        corrupt = first; corrupt.spans[0].hostEnd.timescale = 0
        XCTAssertThrowsError(try corrupt.validated())
        corrupt = first; corrupt.spans[0].frameStart = 1
        XCTAssertThrowsError(try corrupt.validated())
        XCTAssertThrowsError(try first.appending(mapping(frames: 100, start: 999, end: 999.1)))
        XCTAssertNil(first.hostTime(atFrame: .infinity))
    }

    func testCarrierBindsExactFrameAndRateCopiesAndNeverConfersCrossContextAuthority() throws {
        let original = try sample()
        let originalMapping = mapping(frames: 160, start: 1_000, end: 1_000.010001)
        try MeetingCaptureClockMetadata.attach(mapping: originalMapping, clockID: clockID, sourceID: sourceID,
            producerEpoch: 4, to: original)
        XCTAssertThrowsError(try MeetingCaptureClockMetadata.attach(mapping: originalMapping, clockID: UUID(),
            sourceID: sourceID, producerEpoch: 4, to: original), "A packet's recording owner is immutable")
        let exact = try sample()
        try MeetingCaptureClockMetadata.copyExact(from: original, to: exact)
        XCTAssertEqual(MeetingCaptureClockMetadata.read(from: original), MeetingCaptureClockMetadata.read(from: exact))
        var retimed: CMSampleBuffer?
        var changedTiming = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 16_000),
            presentationTimeStamp: CMTime(seconds: 1_001, preferredTimescale: 16_000), decodeTimeStamp: .invalid)
        XCTAssertEqual(CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: original,
            sampleTimingEntryCount: 1, sampleTimingArray: &changedTiming, sampleBufferOut: &retimed), noErr)
        XCTAssertNil(MeetingCaptureClockMetadata.read(from: try XCTUnwrap(retimed)),
            "Automatically propagated attachments cannot authorize an independently retimed buffer")
        XCTAssertThrowsError(try MeetingCaptureClockMetadata.copyExact(from: original, to: sample(frames: 159)))
        XCTAssertThrowsError(try MeetingCaptureClockMetadata.copyExact(from: original, to: sample(rate: 48_000)))
        XCTAssertThrowsError(try MeetingCaptureClockMetadata.copyExact(from: original, to: sample(at: 1_001)))
        XCTAssertThrowsError(try MeetingCaptureClockMetadata.attach(mapping: originalMapping, clockID: clockID,
            sourceID: sourceID, producerEpoch: 4, to: sample(frames: 159)))
        let converter = try MeetingCapturePCMConverter()
        let input = try pcm(rate: 48_000, frames: 480)
        let current = packet(mapping(frames: 480, start: 1_000, end: 1_000.01))
        _ = try converter.convert(input, presentationTime: CMTime(seconds: 1_000, preferredTimescale: 48_000), clockPacket: current)
        XCTAssertThrowsError(try converter.convert(input, presentationTime: CMTime(seconds: 1_000.01, preferredTimescale: 48_000),
            clockPacket: packet(mapping(frames: 480, start: 1_000.01, end: 1_000.02), source: UUID())))
        XCTAssertThrowsError(try converter.convert(input, presentationTime: CMTime(seconds: 1_000.01, preferredTimescale: 48_000)))
    }

    func testNativeConversionAndFiniteTailRetainMeasuredHostCoverageAtBothSupportedRates() throws {
        for rate in [44_100.0, 48_000.0] {
            for target in [16_000.0, 48_000.0] {
                let converter = try MeetingCapturePCMConverter(targetSampleRate: target)
                let frames = AVAudioFrameCount(rate / 100)
                let input = try pcm(rate: rate, frames: frames)
                let drift = -7e-6
                let count = 200
                var emitted: Int64 = 0, previousHostEnd: Double?
                func consume(_ sample: CMSampleBuffer?) throws {
                    guard let sample else { return }
                    let proof = try XCTUnwrap(MeetingCaptureClockMetadata.read(from: sample))
                    XCTAssertEqual(proof.clockID, clockID); XCTAssertEqual(proof.sourceID, sourceID)
                    XCTAssertEqual(proof.mapping.frameCount, Int64(CMSampleBufferGetNumSamples(sample)))
                    let start = try XCTUnwrap(proof.mapping.hostTime(atFrame: 0)).seconds
                    let end = try XCTUnwrap(proof.mapping.hostTime(atFrame: Double(proof.mapping.frameCount), side: .end)).seconds
                    XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample).seconds, start, accuracy: 1e-9)
                    if let previousHostEnd { XCTAssertEqual(start, previousHostEnd, accuracy: 2e-9) }
                    previousHostEnd = end
                    emitted += proof.mapping.frameCount
                }
                for index in 0..<count {
                    let start = 1_002 + Double(index) * 0.01 * (1 + drift)
                    let end = 1_002 + Double(index + 1) * 0.01 * (1 + drift)
                    try consume(converter.convert(input, presentationTime: CMTime(seconds: start, preferredTimescale: 1_000_000_000),
                        clockPacket: packet(mapping(frames: Int64(frames), start: start, end: end))))
                    XCTAssertLessThan(converter.retainedClockSpanCount, 10)
                }
                try consume(converter.finish())
                XCTAssertEqual(emitted, Int64(target * 2), "Finite conversion tail retains every measured output frame")
                XCTAssertEqual(try XCTUnwrap(previousHostEnd), 1_002 + 2 * (1 + drift), accuracy: 2e-9)
                XCTAssertEqual(converter.retainedClockSpanCount, 0)
            }
        }
    }

    func testExplicitBoundaryRequiresFreshConverterAndKeepsTailBeforeGap() throws {
        let converter = try MeetingCapturePCMConverter()
        let input = try pcm(rate: 48_000, frames: 4_800)
        _ = try converter.convert(input, presentationTime: CMTime(seconds: 1_000, preferredTimescale: 48_000),
            clockPacket: packet(mapping(frames: 4_800, start: 1_000, end: 1_000.1)))
        let afterGap = packet(mapping(frames: 4_800, start: 1_002.5, end: 1_002.6, boundary: true))
        XCTAssertThrowsError(try converter.convert(input, presentationTime: CMTime(seconds: 1_002.5, preferredTimescale: 48_000), clockPacket: afterGap))
        if let tail = try converter.finish(), let last = MeetingCaptureClockMetadata.read(from: tail) {
            XCTAssertLessThanOrEqual(try XCTUnwrap(last.mapping.hostTime(atFrame: Double(last.mapping.frameCount), side: .end)).seconds, 1_000.1 + 1e-9)
        }
        let resumed = try MeetingCapturePCMConverter()
        let first = try resumed.convert(input, presentationTime: CMTime(seconds: 1_002.5, preferredTimescale: 48_000), clockPacket: afterGap)
        if let first { XCTAssertTrue(try XCTUnwrap(MeetingCaptureClockMetadata.read(from: first)).mapping.spans[0].discontinuityBefore) }
    }

    func testFractionalResamplingConsumesTheBoundaryMarkerExactlyOnceAcrossConsecutiveOutputs() throws {
        let converter = try MeetingCapturePCMConverter()
        let timeline = try MeetingPCMSourceTimeline(originSeconds: 1_000, recordingTimePolicy: .hostMonotonicV1)
        let input = try pcm(rate: 48_000, frames: 256)
        var frames = 0, outputCount = 0, boundaryCount = 0
        func consume(_ sample: CMSampleBuffer?) throws {
            guard let sample else { return }
            let packet = try XCTUnwrap(MeetingCaptureClockMetadata.read(from: sample))
            boundaryCount += packet.mapping.spans.filter(\.discontinuityBefore).count
            let discontinuous = try timeline.record(sourceStartSample: frames,
                frameCount: CMSampleBufferGetNumSamples(sample),
                presentationTime: CMSampleBufferGetPresentationTimeStamp(sample).seconds, clockMapping: packet.mapping)
            XCTAssertFalse(discontinuous, "A retained fraction of the first source span is still the same continuous epoch")
            frames += CMSampleBufferGetNumSamples(sample); outputCount += 1
        }
        for index in 0..<20 {
            let start = 1_000 + Double(index * 256) / 48_000
            let end = 1_000 + Double((index + 1) * 256) / 48_000
            try consume(converter.convert(input, presentationTime: CMTime(seconds: start, preferredTimescale: 1_000_000_000),
                clockPacket: packet(mapping(frames: 256, start: start, end: end, boundary: index == 0))))
        }
        try consume(converter.finish())
        XCTAssertGreaterThan(outputCount, 2)
        XCTAssertEqual(boundaryCount, 1)
        XCTAssertEqual(frames, 20 * 256 / 3)
        XCTAssertFalse(timeline.hasGaps)
    }
}
