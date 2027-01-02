import AudioToolbox
import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

final class MeetingAudioFilePCMChunkSinkTests: XCTestCase {
    private typealias AudioList = MeetingAudioFilePCMChunkSink.AudioList

    func testPackingPreservesFloatBitsAndChannelOrderIncludingShortBuffers() throws {
        let values: [Float] = [-0.0, 0, .leastNonzeroMagnitude, -.leastNormalMagnitude, .greatestFiniteMagnitude, -2.5, 1.25]
        for channels in [1, 2, 3, 8] {
            for interleaved in [true, false] {
                let format = try self.format(channels, interleaved: interleaved)
                for frames in [1, 2, 3, 17, 341, 4_800] {
                    let samples = (0..<frames * channels).map { values[$0 % values.count] }
                    let list = try autoreleasepool {
                        try AudioList(sampleBuffer: self.buffer(samples, format: format))
                    }
                    let packed = try list.interleavedFloat32(frames: frames, channels: channels, inputASBD: format.streamDescription.pointee)
                    XCTAssertEqual(packed, samples.withUnsafeBytes { Data($0) }, "\(channels) channels, \(frames) frames, interleaved \(interleaved)")
                }
            }
        }
    }

    func testRejectsNonFiniteValuesInEveryChannelAndAtBothEnds() throws {
        for channels in [1, 2, 3] {
            for interleaved in [true, false] {
                let format = try self.format(channels, interleaved: interleaved)
                for bad in [Float.nan, -.signalingNaN, .infinity, -.infinity] {
                    for channel in 0..<channels {
                        // One to three Float values fit in inline Data. Validation must not outlive its storage.
                        for (frames, frame) in [(1, 0), (2, 1), (3, 2), (17, 0), (17, 8), (17, 16)] {
                            var samples = [Float](repeating: -.greatestFiniteMagnitude, count: frames * channels)
                            samples[frame * channels + channel] = bad
                            let list = try AudioList(sampleBuffer: self.buffer(samples, format: format))
                            XCTAssertThrowsError(try list.interleavedFloat32(frames: frames, channels: channels, inputASBD: format.streamDescription.pointee)) {
                                XCTAssertEqual($0 as? MeetingPCMSinkError, .nonFiniteSample)
                            }
                        }
                    }
                }
            }
        }
    }

    func testRejectsIncorrectBufferTopologySizesAndOverflow() throws {
        let planar = try self.format(2, interleaved: false)
        let packed = try self.format(2, interleaved: true)
        for format in [planar, packed] {
            let list = try AudioList(sampleBuffer: self.buffer([1, 2, 3, 4], format: format))
            func reject(_ frames: Int, _ channels: Int, _ description: AVAudioFormat) {
                XCTAssertThrowsError(try list.interleavedFloat32(frames: frames, channels: channels, inputASBD: description.streamDescription.pointee)) {
                    guard case .invalidSampleBuffer = $0 as? MeetingPCMSinkError else { return XCTFail("Unexpected error \($0)") }
                }
            }
            reject(2, 2, format.isInterleaved ? planar : packed)
            reject(2, 1, format)
            reject(2, Int.max, format)
            reject(1, 2, format)
            reject(3, 2, format)
            reject(Int.max, 2, format)
            reject(0, 2, format)
        }
    }

    func testMutableWriterCopyDoesNotAliasCaptureOrLaterPackets() throws {
        let format = try self.format(1, interleaved: false)
        let samples = (0..<341).map { Float($0) / 17 }
        let input = try self.buffer(samples, format: format)
        func pack() throws -> Data {
            try AudioList(sampleBuffer: input).interleavedFloat32(frames: samples.count, channels: 1, inputASBD: format.streamDescription.pointee)
        }
        var writerCopy = try pack()
        writerCopy.resetBytes(in: writerCopy.indices)
        XCTAssertEqual(try pack(), samples.withUnsafeBytes { Data($0) })
        XCTAssertEqual(writerCopy, Data(count: samples.count * MemoryLayout<Float>.size))
    }

    func testCAFSkipsBadPacketAndAppendsNextLayoutAtTheCorrectOffset() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = MeetingAudioFilePCMChunkSink(sessionDirectory: directory)
        let planar = try self.format(2, interleaved: false)
        let packed = try self.format(2, interleaved: true)
        let first: [Float] = [-0.0, 2, -1.5, 3, 4, -.leastNonzeroMagnitude]
        let last: [Float] = [5, 6]
        try sink.begin(relativeFilePath: "mixed.caf", format: planar)
        XCTAssertEqual(try sink.append(self.buffer(first, format: planar)).framesWritten, 3)
        XCTAssertThrowsError(try sink.append(self.buffer([1, 2, 3, -.infinity], format: planar, start: 3))) {
            XCTAssertEqual($0 as? MeetingPCMSinkError, .nonFiniteSample)
        }
        let receipt = try sink.append(self.buffer(last, format: packed, start: 5))
        XCTAssertEqual(receipt.presentationStart, CMTime(value: 5, timescale: 48_000))
        XCTAssertEqual(receipt.framesAccepted, 1)
        XCTAssertEqual(receipt.framesWritten, 1)
        let result = try sink.finalize().get()
        XCTAssertEqual(result.frameCount, 4)
        XCTAssertEqual(result.channelCount, 2)

        let file = try AVAudioFile(forReading: directory.appendingPathComponent(result.relativeFilePath), commonFormat: .pcmFormatFloat32, interleaved: true)
        let read = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4))
        try file.read(into: read)
        let actual = try withExtendedLifetime(read) {
            let audio = read.audioBufferList.pointee.mBuffers
            return Data(bytes: try XCTUnwrap(audio.mData), count: Int(audio.mDataByteSize))
        }
        XCTAssertEqual(actual, (first + last).withUnsafeBytes { Data($0) })
    }

    func testMaskedPacketsKeepTheirTimeEverySampleAndTheLiveInput() throws {
        let original = (0..<3_000).map { sin(Float($0) * 0.1) * 0.45 }
        let changed = self.masked(original)
        XCTAssertNotEqual(changed, original)
        let packets = MeetingMaskedPackets(mask: MeetingVoiceMask(seed: 127))
        // The same sound twice, with a hole between: the second time starts as if nothing had been before.
        for (start, offsets) in [(0, [0, 1, 342, 1_024, 3_000]), (3_100, [0, 480, 3_000])] {
            var given: [CMSampleBuffer] = [], finished: [MeetingMaskedPackets.Packet] = []
            for (first, end) in zip(offsets, offsets.dropFirst()) {
                let block = try self.packet(Array(original[first..<end]), at: start + first)
                let answer = packets.push(.init(sample: block, producerEpoch: 1, isPaused: false))
                XCTAssertTrue(answer.failures.isEmpty)
                XCTAssertEqual(try self.samples(block), Array(original[first..<end]), "Live recognition hears the original")
                given.append(block)
                finished += answer.finished
            }
            XCTAssertLessThan(finished.count, given.count, "The last packet waits for its sound")
            finished += packets.finish().finished
            XCTAssertEqual(finished.map { CMSampleBufferGetPresentationTimeStamp($0.sample) }, given.map(CMSampleBufferGetPresentationTimeStamp))
            XCTAssertEqual(finished.map { CMSampleBufferGetNumSamples($0.sample) }, given.map(CMSampleBufferGetNumSamples))
            XCTAssertEqual(try finished.flatMap { try self.samples($0.sample) }, changed)
        }
        XCTAssertTrue(packets.finish().finished.isEmpty)
    }

    func testMaskedSoundIsNotCarriedAcrossACut() throws {
        let speech = (0..<1_600).map { sin(Float($0) * 0.1) * 0.45 }, silence = [Float](repeating: 0, count: 1_600)
        // A pause, lost input, time that runs backwards and another producer.
        for (next, epoch, isPaused) in [(1_600, UInt64(1), true), (1_601, 1, false), (1_599, 1, false), (1_600, 2, false)] {
            let packets = MeetingMaskedPackets(mask: MeetingVoiceMask(seed: 127))
            XCTAssertTrue(packets.push(.init(sample: try self.packet(speech, at: 0), producerEpoch: 1, isPaused: false)).finished.isEmpty)
            let atTheCut = packets.push(.init(sample: try self.packet(silence, at: next), producerEpoch: epoch, isPaused: isPaused)).finished
            XCTAssertEqual(try atTheCut.map { try self.samples($0.sample) }, [self.masked(speech)], "The sound before the cut is whole")
            let after = packets.finish().finished
            XCTAssertEqual(try after.map { try self.samples($0.sample) }, [silence])
            XCTAssertEqual(after.map(\.producerEpoch), [epoch])
            XCTAssertEqual(after.map(\.isPaused), [isPaused])
        }
    }

    func testAPacketThatCannotBeMaskedIsRefusedAndLosesNothingElse() throws {
        let speech = (0..<1_600).map { sin(Float($0) * 0.1) * 0.45 }
        for (values, rate) in [(speech, 48_000.0), ([0.1, .nan, 0.1], 16_000)] {
            let packets = MeetingMaskedPackets(mask: MeetingVoiceMask(seed: 127))
            XCTAssertTrue(packets.push(.init(sample: try self.packet(speech, at: 0), producerEpoch: 1, isPaused: false)).finished.isEmpty)
            let refused = packets.push(.init(sample: try self.packet(values, at: 1_600, rate: rate), producerEpoch: 1, isPaused: false))
            XCTAssertEqual(refused.failures.count, 1)
            XCTAssertEqual(try refused.finished.map { try self.samples($0.sample) }, [self.masked(speech)])
            XCTAssertTrue(packets.finish().finished.isEmpty)
        }
    }

    /// The last syllable before Stop is shorter than the delay of the mask.
    func testAMaskedRecordingKeepsItsLastSoundInItsPlace() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let track = MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "fixture", sourceDisplayName: "Fixture", format: nil,
                                      timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil),
                                      health: .waiting, chunks: [])
        let writer = try MeetingAudioChunkWriter.withAFileForEachChunk(in: directory) {
            try .init(track: track, sessionDirectory: directory, chunkDuration: 60, eventHandler: { _ in }, maskSavedVoices: true)
        }
        let frames = 8_000, syllable = 480
        let sound = (0..<frames).map { $0 < frames - syllable ? 0 : sin(Float($0) * 0.1) * 0.45 }
        for start in stride(from: 0, to: frames, by: 160) {
            XCTAssertTrue(writer.enqueue(try self.packet(Array(sound[start..<start + 160]), at: start)))
        }
        let stopped = await writer.stop()
        XCTAssertEqual(stopped.health.droppedSampleCount, 0)
        let chunk = try XCTUnwrap(stopped.chunks.first)
        XCTAssertEqual(stopped.chunks.count, 1)
        XCTAssertEqual(chunk.presentationEnd.seconds - chunk.presentationStart.seconds, 0.5, accuracy: 0.000_1)
        let file = try AVAudioFile(forReading: chunk.fileURL(relativeTo: directory))
        let saved = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: saved)
        XCTAssertEqual(Int(saved.frameLength), frames)
        let samples = try Array(UnsafeBufferPointer(start: XCTUnwrap(saved.floatChannelData)[0], count: Int(saved.frameLength)))
        XCTAssertTrue(samples.prefix(frames - syllable - MeetingVoiceMask.delay).allSatisfy { $0 == 0 })
        XCTAssertGreaterThan(samples.suffix(syllable).map(abs).max() ?? 0, 0.05)
    }

    /// What one uncut sound becomes, at its own time.
    private func masked(_ input: [Float]) -> [Float] {
        var output = input + [Float](repeating: 0, count: MeetingVoiceMask.delay)
        output.withUnsafeMutableBufferPointer { MeetingVoiceMask(seed: 127).process($0) }
        return Array(output.dropFirst(MeetingVoiceMask.delay))
    }

    private func packet(_ samples: [Float], at frame: Int, rate: Double = 16_000) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        return try self.buffer(samples, format: format, start: Int64(frame), rate: CMTimeScale(rate))
    }

    private func samples(_ sample: CMSampleBuffer) throws -> [Float] {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        return try AudioList(sampleBuffer: sample)
            .interleavedFloat32(frames: CMSampleBufferGetNumSamples(sample), channels: 1, inputASBD: format.streamDescription.pointee)
            .withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    private func format(_ channels: Int, interleaved: Bool) throws -> AVAudioFormat {
        let tag: AudioChannelLayoutTag
        switch channels {
        case 1: tag = kAudioChannelLayoutTag_Mono
        case 2: tag = kAudioChannelLayoutTag_Stereo
        default: tag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
        }
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: tag))
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: interleaved, channelLayout: layout)
    }

    private func buffer(_ samples: [Float], format: AVAudioFormat, start: Int64 = 0, rate: CMTimeScale = 48_000) throws -> CMSampleBuffer {
        let channels = Int(format.channelCount)
        let frames = samples.count / channels
        let input = format.isInterleaved ? samples : (0..<channels).flatMap { channel in
            (0..<frames).map { samples[$0 * channels + channel] }
        }
        let block = try CMBlockBuffer(length: input.count * MemoryLayout<Float>.size)
        try input.withUnsafeBytes { try block.replaceDataBytes(with: $0) }
        let timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: rate),
            presentationTimeStamp: CMTime(value: start, timescale: rate),
            decodeTimeStamp: .invalid
        )
        return try CMSampleBuffer(dataBuffer: block, formatDescription: format.formatDescription, numSamples: frames, sampleTimings: [timing], sampleSizes: [])
    }
}
