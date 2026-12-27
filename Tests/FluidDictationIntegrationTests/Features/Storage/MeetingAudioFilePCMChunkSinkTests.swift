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

    func testSavedVoiceMaskSurvivesPacketSplitsAndResetsWithoutChangingTheLiveInput() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let mask = MeetingVoiceMask(seed: 127)
        let sink = MeetingAudioFilePCMChunkSink(sessionDirectory: directory, voiceMask: mask)
        try sink.begin(relativeFilePath: "masked.caf", format: format)
        let original = (0..<1024).map { sin(Float($0) * 0.1) * 0.45 }
        var expected = original
        let reference = MeetingVoiceMask(seed: 127)
        expected.withUnsafeMutableBufferPointer { reference.process($0) }
        XCTAssertNotEqual(expected, original)
        var frame: Int64 = 0
        for offsets in [[0, 1, 342, 1024], [0, 480, 1024]] {
            mask.reset()
            for (first, end) in zip(offsets, offsets.dropFirst()) {
                let input = Array(original[first..<end])
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(input.count)))
                buffer.frameLength = buffer.frameCapacity
                let samples = try XCTUnwrap(buffer.floatChannelData)[0]
                for index in input.indices { samples[index] = input[index] }
                let block = try MeetingCapturePCMConverter.sampleBuffer(buffer: buffer, presentationTime: CMTime(value: frame, timescale: 16_000))
                let receipt = try sink.append(block)
                let live = try AudioList(sampleBuffer: block)
                    .interleavedFloat32(frames: input.count, channels: 1, inputASBD: format.streamDescription.pointee)
                XCTAssertEqual(live, input.withUnsafeBytes { Data($0) })
                XCTAssertEqual(receipt.framesWritten, Int64(input.count))
                frame += receipt.framesWritten
            }
        }
        let result = try sink.finalize().get()
        XCTAssertEqual(result.frameCount, frame)
        let file = try AVAudioFile(forReading: directory.appendingPathComponent(result.relativeFilePath))
        let saved = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frame)))
        try file.read(into: saved)
        XCTAssertEqual(Int64(saved.frameLength), frame)
        let channel = try XCTUnwrap(saved.floatChannelData)[0]
        XCTAssertEqual((0..<Int(saved.frameLength)).map { channel[$0].bitPattern }, (expected + expected).map(\.bitPattern))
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

    private func buffer(_ samples: [Float], format: AVAudioFormat, start: Int64 = 0) throws -> CMSampleBuffer {
        let channels = Int(format.channelCount)
        let frames = samples.count / channels
        let input = format.isInterleaved ? samples : (0..<channels).flatMap { channel in
            (0..<frames).map { samples[$0 * channels + channel] }
        }
        let block = try CMBlockBuffer(length: input.count * MemoryLayout<Float>.size)
        try input.withUnsafeBytes { try block.replaceDataBytes(with: $0) }
        let timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: CMTime(value: start, timescale: 48_000),
            decodeTimeStamp: .invalid
        )
        return try CMSampleBuffer(dataBuffer: block, formatDescription: format.formatDescription, numSamples: frames, sampleTimings: [timing], sampleSizes: [])
    }
}
