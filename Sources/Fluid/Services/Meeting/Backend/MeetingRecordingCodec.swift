@preconcurrency import AVFoundation
import Foundation

nonisolated extension MeetingRecordingStream {
    /// AAC-LC, one packet of 1024 frames after the other. Long-term average: a quiet stretch costs almost nothing.
    final class Encoder {
        struct Packets { var sizes: [UInt16] = []; var payload = Data() }

        /// The bit rate that the sound of 0.9.2 was measured with.
        static let bitRatePerChannel = 48_000

        let sampleRate: Double
        let channelCount: Int
        let description: Data
        let priming: Int64
        private let converter: AVAudioConverter
        private let input: AVAudioFormat
        private let output: AVAudioFormat

        /// AAC knows a fixed set of rates; others are converted on the way in.
        static func rate(for rate: Double) -> Double {
            let known: [Double] = [8000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000]
            return known.first { $0 >= rate } ?? 48_000
        }

        init(sampleRate: Double, channelCount: Int) throws {
            var asbd = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0,
                mFramesPerPacket: UInt32(Container.framesPerPacket), mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channelCount), mBitsPerChannel: 0, mReserved: 0)
            guard let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: AVAudioChannelCount(channelCount), interleaved: true),
                  let output = AVAudioFormat(streamDescription: &asbd), let converter = AVAudioConverter(from: input, to: output)
            else { throw Container.Failure.encoderUnavailable("\(sampleRate) Hz, \(channelCount) channels") }
            converter.bitRateStrategy = AVAudioBitRateStrategy_LongTermAverage
            let wanted = Self.bitRatePerChannel * channelCount
            let offered = converter.applicableEncodeBitRates?.map(\.intValue).filter { $0 > 0 } ?? []
            converter.bitRate = offered.filter { $0 <= wanted }.max() ?? offered.min() ?? wanted
            guard let description = converter.magicCookie, !description.isEmpty else { throw Container.Failure.encoderUnavailable("no description") }
            self.sampleRate = sampleRate; self.channelCount = channelCount; self.description = description
            self.converter = converter; self.input = input; self.output = output
            // The converter only reports its delay once it runs. This one is thrown away afterwards.
            self.priming = try Self.measuredPriming(input: input, output: output)
        }

        private static func measuredPriming(input: AVAudioFormat, output: AVAudioFormat) throws -> Int64 {
            guard let converter = AVAudioConverter(from: input, to: output) else { throw Container.Failure.encoderUnavailable("no converter") }
            _ = try Self.run(converter, output: output, samples: Data(count: 4096 * 4 * Int(input.channelCount)), input: input, ending: false)
            let frames = Int64(converter.primeInfo.leadingFrames)
            return frames > 0 ? frames : 2112
        }

        func encode(_ samples: Data) throws -> Packets {
            try Self.run(self.converter, output: self.output, samples: samples, input: self.input, ending: false)
        }

        /// Everything the encoder still holds. It can go on afterwards, as after a new start.
        func finish() throws -> Packets {
            defer { self.converter.reset() }
            return try Self.run(self.converter, output: self.output, samples: Data(), input: self.input, ending: true)
        }

        private static func run(_ converter: AVAudioConverter, output: AVAudioFormat, samples: Data, input: AVAudioFormat, ending: Bool) throws -> Packets {
            var result = Packets()
            var source = try MeetingRecordingStream.buffer(samples, input)
            while true {
                // Room for one packet: with more, the converter keeps more sound back between two calls.
                let room = AVAudioCompressedBuffer(format: output, packetCapacity: 1, maximumPacketSize: max(1, converter.maximumOutputPacketSize))
                var error: NSError?
                let status = converter.convert(to: room, error: &error) { _, state in
                    if let next = source { source = nil; state.pointee = .haveData; return next }
                    state.pointee = ending ? .endOfStream : .noDataNow
                    return nil
                }
                if status == .error { throw Container.Failure.encodingFailed(error?.localizedDescription ?? "unknown") }
                if room.packetCount > 0, let packet = room.packetDescriptions?.pointee {
                    let size = Int(packet.mDataByteSize)
                    guard size > 0, size <= Int(UInt16.max) else { throw Container.Failure.encodingFailed("packet of \(size) bytes") }
                    result.sizes.append(UInt16(size))
                    result.payload.append(Data(bytes: room.data + Int(packet.mStartOffset), count: size))
                }
                if status != .haveData { return result }
            }
        }
    }

    /// Brings a source that changed its format in the middle of a recording to the format of its track.
    final class Resampler {
        private let converter: AVAudioConverter
        private let input: AVAudioFormat
        private let output: AVAudioFormat

        init(from rate: Double, _ channels: Int, to targetRate: Double, _ targetChannels: Int) throws {
            guard let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: AVAudioChannelCount(channels), interleaved: true),
                  let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: AVAudioChannelCount(targetChannels), interleaved: true),
                  let converter = AVAudioConverter(from: input, to: output)
            else { throw Container.Failure.encoderUnavailable("conversion of \(rate) Hz, \(channels) channels") }
            converter.downmix = channels > targetChannels
            converter.primeMethod = .normal
            self.input = input; self.output = output; self.converter = converter
        }

        func matches(_ rate: Double, _ channels: Int) -> Bool {
            self.input.sampleRate == rate && Int(self.input.channelCount) == channels
        }

        /// Nil ends the stream and returns what is left.
        func convert(_ samples: Data?) throws -> Data {
            var source = try samples.flatMap { try MeetingRecordingStream.buffer($0, self.input) }
            var result = Data()
            while true {
                guard let room = AVAudioPCMBuffer(pcmFormat: self.output, frameCapacity: 4096) else { throw Container.Failure.encodingFailed("no buffer") }
                var error: NSError?
                let status = self.converter.convert(to: room, error: &error) { _, state in
                    if let next = source { source = nil; state.pointee = .haveData; return next }
                    state.pointee = samples == nil ? .endOfStream : .noDataNow
                    return nil
                }
                if status == .error { throw Container.Failure.encodingFailed(error?.localizedDescription ?? "unknown") }
                if room.frameLength > 0, let data = room.floatChannelData?[0] {
                    result.append(Data(bytes: data, count: Int(room.frameLength) * 4 * Int(self.output.channelCount)))
                }
                if status != .haveData { return result }
            }
        }
    }

    static func buffer(_ samples: Data, _ format: AVAudioFormat) throws -> AVAudioPCMBuffer? {
        let frames = samples.count / (4 * Int(format.channelCount))
        guard frames > 0 else { return nil }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)), let target = buffer.floatChannelData?[0]
        else { throw Container.Failure.encodingFailed("no buffer") }
        buffer.frameLength = AVAudioFrameCount(frames)
        samples.withUnsafeBytes { UnsafeMutableRawPointer(target).copyMemory(from: $0.baseAddress ?? UnsafeRawPointer(target), byteCount: frames * 4 * Int(format.channelCount)) }
        return buffer
    }
}
