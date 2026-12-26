@preconcurrency import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import XCTest

// Test doubles without a physical stream need no pause operation. Every production macOS
// capture implementation still has to implement it explicitly.
nonisolated extension MeetingCaptureControlling {
    func setPaused(_: Bool) {}
}

final class MeetingPauseIntegrationTests: XCTestCase {
    private static let frames = 9600

    private func time(_ index: Int) -> CMTime {
        CMTime(value: 50 + Int64(index), timescale: 5)
    }

    private func sample(_ index: Int, context: MeetingRecordingClockContext) throws -> CMSampleBuffer {
        let mapping = try context.mapping(frameCount: Self.frames, start: self.time(index), end: self.time(index + 1),
                                          discontinuityBefore: false)
        let values = (0..<Self.frames).map { Float(0.5 * sin(Double($0) * 2 * .pi / 48)) }
        let sample = try XCTUnwrap(MeetingAECPCMAdapter.synthesize(samples: values, presentationTime: self.time(index)))
        return try context.timedCopy(sample, mapping: mapping, producerEpoch: 1)
    }

    private func maximum(_ sample: CMSampleBuffer) throws -> Float {
        let buffer = try XCTUnwrap(MeetingLiveSampleCopy.copy(sample)).buffer
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        return (0..<Int(buffer.frameLength)).map { abs(channel[$0]) }.max() ?? 0
    }

    /// Both tracks share a pause without sharing their source clocks. Measured audio before Pause
    /// survives a delayed callback. A packet straddling Pause and one delivered after Resume do not.
    func testDelayedAndOverlappingSoundIsSilentInEchoLiveAndSavedAudio() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PichiPause-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1,
                                              machTimebaseDenominator: 1, firstPresentationTime: nil)
        let clock = try MeetingRecordingClock(timebase: timebase)
        let gate = MeetingCapturePauseGate()
        let tracks = [MeetingAudioTrackKind.microphone, .applicationAudio].map {
            MeetingAudioTrack(id: UUID(), kind: $0, sourceIdentifier: $0.rawValue, sourceDisplayName: "Synthetic",
                              format: nil, timebase: timebase, health: .waiting, chunks: [])
        }
        let writers = try tracks.map {
            try MeetingAudioChunkWriter(track: $0, sessionDirectory: directory, chunkDuration: 60,
                                        eventHandler: { _ in }, pauseGate: gate, clockContext: clock.source($0.id))
        }
        gate.setPaused(true, at: self.time(2) - CMTime(value: 1, timescale: 1_000_000))
        for index in 0..<4 {
            if index == 2 { gate.setPaused(false, at: self.time(3)) }
            for (track, writer) in zip(tracks, writers) {
                let source = try self.sample(index, context: clock.source(track.id))
                let silent = index == 1 || index == 2
                let live = try XCTUnwrap(gate.silencingPaused(source))
                let echo = try XCTUnwrap(writer.sampleForEchoCancellation(source))
                for admitted in [live, echo] {
                    XCTAssertEqual(try self.maximum(admitted), silent ? 0 : 0.5, accuracy: 0.001)
                    XCTAssertEqual(MeetingCaptureClockMetadata.read(from: admitted), MeetingCaptureClockMetadata.read(from: source))
                }
                XCTAssertEqual(try self.maximum(source), 0.5, accuracy: 0.001)
                XCTAssertTrue(writer.enqueue(source))
                let snapshot = await writer.snapshot()
                XCTAssertEqual(snapshot.health.droppedSampleCount, 0)
                XCTAssertEqual(snapshot.health.silentForSeconds, 0)
            }
        }

        let finished = [await writers[0].stop(), await writers[1].stop()]
        for track in finished {
            XCTAssertEqual(track.health.droppedSampleCount, 0)
            XCTAssertEqual(track.chunks.count, 1)
            let chunk = try XCTUnwrap(track.chunks.first)
            XCTAssertTrue(chunk.discontinuities.isEmpty)
            XCTAssertEqual(chunk.clockMapping?.frameCount, Int64(4 * Self.frames))
            let place = try XCTUnwrap(chunk.storedSound.place)
            let reader = try MeetingRecordingReader(url: chunk.fileURL(relativeTo: directory),
                                                     track: place.track, frames: place.frames)
            XCTAssertEqual(reader.length, Int64(4 * Self.frames))
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: AVAudioFrameCount(Self.frames)))
            for index in 0..<4 {
                try reader.read(into: pcm)
                let channel = try XCTUnwrap(pcm.floatChannelData?[0])
                XCTAssertEqual(Int(pcm.frameLength), Self.frames)
                // AAC has overlapping transform windows. Check the interior of each 200 ms packet.
                let peak = (2400..<7200).map { abs(channel[$0]) }.max() ?? 0
                if index == 1 || index == 2 { XCTAssertLessThan(peak, 0.01) }
                else { XCTAssertGreaterThan(peak, 0.2) }
            }
        }
    }

    func testAnInvalidDelayedPacketCannotExposeAudioAfterResume() throws {
        let gate = MeetingCapturePauseGate()
        gate.setPaused(true, at: self.time(1))
        gate.setPaused(false, at: self.time(3))
        let sample = try XCTUnwrap(MeetingAECPCMAdapter.synthesize(samples: [0.5], presentationTime: self.time(2)))
        XCTAssertEqual(CMSampleBufferInvalidate(sample), noErr)
        XCTAssertTrue(gate.excludes(sample))
        XCTAssertNil(gate.silencingPaused(sample))
    }

    func testAFullPauseHistoryStillExcludesOldSoundAndAdmitsNewSound() throws {
        let gate = MeetingCapturePauseGate()
        let clock = try MeetingRecordingClock(timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1,
                                                             machTimebaseDenominator: 1, firstPresentationTime: nil))
        let context = clock.source(UUID())
        for index in 0...1024 {
            gate.setPaused(true, at: self.time(index * 2))
            gate.setPaused(false, at: self.time(index * 2 + 1))
        }
        XCTAssertTrue(try gate.excludes(self.sample(0, context: context)))
        XCTAssertTrue(try gate.excludes(self.sample(2048, context: context)))
        XCTAssertFalse(try gate.excludes(self.sample(2049, context: context)))
        gate.reset()
        XCTAssertFalse(try gate.excludes(self.sample(0, context: context)))
    }
}
