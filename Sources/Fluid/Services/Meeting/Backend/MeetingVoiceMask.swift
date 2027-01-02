import Accelerate
import CoreMedia
import Foundation

/// Changes the voice of a single, serially owned 16 kHz mono recording stream and keeps the words clear.
///
/// Each short frame is split into its fine structure (the pitch) and its smooth outline (the vocal tract).
/// The pitch moves to another register, the outline is stretched unevenly, and the loudness follows the
/// source. The amounts are drawn once per recording. Words, timing and manner of speaking stay as they
/// were: the result hides how a person sounds, it does not make them anonymous.
///
/// Every sample that goes in gives one back, `delay` samples later.
nonisolated final class MeetingVoiceMask {
    /// 40 ms at 16 kHz.
    static let delay = frameLength

    private static let rate: Float = 16_000
    private static let frameLength = 640
    private static let hop = 128
    private static let fourier = Fourier(log2n: 10)
    private static let size = 1_024
    private static let bins = 513
    private static let lifter = 40
    /// Periodic Hann at a fifth of its length: its squares add up to 1.875.
    private static let window = (0..<frameLength).map { 0.5 - 0.5 * cos(2 * Float.pi * Float($0) / Float(frameLength)) }
    private static let overlap: Float = 1.875
    private static let pitchLags = 40...266
    private static let windowCorrelation: [Float] = (0...pitchLags.upperBound + 1).map { lag in
        var sum: Float = 0
        for index in 0..<(frameLength - lag) { sum += window[index] * window[index + lag] }
        return sum
    }

    /// One way to move a voice: a low voice goes up and a high one goes down.
    private struct Target {
        /// Where the outline of each output bin comes from, in input bins.
        let source: [Float]
        let tilt: [Float]
        let logPitch: Float
    }

    private let up: Target
    private let down: Target

    // One piece of memory for everything that is as long as a frame: this runs 125 times a second.
    private let memory = Memory(count: 3 * hop + 2 * frameLength + 10 * bins + size)

    // The stream: what came in, what waits to go out.
    private let frame, sum: UnsafeMutablePointer<Float>
    private let incoming, outgoing, source: UnsafeMutablePointer<Float>
    private var filled = 0

    // The voice.
    private let phase: UnsafeMutablePointer<Float>
    private var lastLag = 0
    private var meanLogPitch: Float?
    private var raises: Bool?
    private var sourceLevel: Float = 0
    private var outputLevel: Float = 0
    private var gain: Float = 0

    // Working space of one frame.
    private let real, imaginary, magnitude, logMagnitude, outline, scratch: UnsafeMutablePointer<Float>
    private let outputReal, outputImaginary, nextPhase, time: UnsafeMutablePointer<Float>
    private var peaks: [Int] = []

    convenience init() {
        self.init(seed: UInt32.random(in: .min ... .max))
    }

    /// Explicit profiles allow reproducible evaluation. Production draws a fresh profile for
    /// each writer. It is independent of the input voice and is never persisted.
    init(seed: UInt32) {
        var random = Generator(state: UInt64(seed))
        let register = random.unit()
        let amount = 0.22 * (0.85 + 0.3 * random.unit())
        let tilt = 4 * (2 * random.unit() - 1)
        self.up = Self.target(pitch: 185 + 35 * register, warp: 1 + amount, tilt: tilt, random: &random)
        self.down = Self.target(pitch: 105 + 30 * register, warp: 1 - amount, tilt: tilt, random: &random)
        self.peaks.reserveCapacity(Self.bins / 2)
        (self.frame, self.sum) = (self.memory.take(Self.frameLength), self.memory.take(Self.frameLength))
        (self.incoming, self.outgoing, self.source) = (self.memory.take(Self.hop), self.memory.take(Self.hop), self.memory.take(Self.hop))
        (self.phase, self.nextPhase) = (self.memory.take(Self.bins), self.memory.take(Self.bins))
        (self.real, self.imaginary) = (self.memory.take(Self.bins), self.memory.take(Self.bins))
        (self.outputReal, self.outputImaginary) = (self.memory.take(Self.bins), self.memory.take(Self.bins))
        (self.magnitude, self.logMagnitude) = (self.memory.take(Self.bins), self.memory.take(Self.bins))
        (self.outline, self.scratch) = (self.memory.take(Self.bins), self.memory.take(Self.bins))
        self.time = self.memory.take(Self.size)
    }

    private static func target(pitch: Float, warp: Float, tilt: Float, random: inout Generator) -> Target {
        // Each part of the spectrum moves by its own factor, in order, and the top stays at the top.
        let from: [Float] = [0, 500, 1_500, 2_600, 4_000, 5_500]
        var to: [Float] = []
        for knot in from {
            let moved = knot * warp * exp(0.06 * (2 * random.unit() - 1))
            to.append(min(7_900, max(moved, (to.last ?? -1) + 1)))
        }
        let knots = zip(from + [8_000], to + [8_000]).map { (from: $0, to: $1) }
        let source = (0..<self.bins).map { bin -> Float in
            let frequency = Float(bin) * self.rate / Float(self.size)
            let next = min(knots.count - 1, max(1, knots.firstIndex { $0.to >= frequency } ?? knots.count - 1))
            let (low, high) = (knots[next - 1], knots[next])
            let share = (frequency - low.to) / (high.to - low.to)
            return (low.from + share * (high.from - low.from)) * Float(self.size) / self.rate
        }
        let slope = (0..<self.bins).map { bin -> Float in
            tilt / 8.686 * log2(max(200, Float(bin) * self.rate / Float(self.size)) / 1_000)
        }
        return Target(source: source, tilt: slope, logPitch: log(pitch))
    }

    private static let unknownVoice: Float = 1.35

    /// Forget the voice and the waiting sound at an explicit recording gap.
    func reset() {
        self.memory.clear()
        self.filled = 0
        self.lastLag = 0
        self.meanLogPitch = nil
        self.raises = nil
        self.sourceLevel = 0
        self.outputLevel = 0
        self.gain = 0
    }

    func process(_ samples: UnsafeMutableBufferPointer<Float>) {
        // About 15 ms, in samples.
        let keep: Float = 0.995_842
        for offset in samples.indices {
            let sample = samples[offset]
            self.incoming[self.filled] = sample.isFinite ? max(-1, min(1, sample)) : 0
            let original = self.source[self.filled], changed = self.outgoing[self.filled]
            self.sourceLevel = keep * self.sourceLevel + (1 - keep) * original * original
            self.outputLevel = keep * self.outputLevel + (1 - keep) * changed * changed
            let wanted = ((self.sourceLevel + 1e-9) / (self.outputLevel + 1e-9)).squareRoot()
            self.gain = keep * self.gain + (1 - keep) * min(8, max(0.05, wanted))
            samples[offset] = min(1, max(-1, changed * self.gain))
            self.filled += 1
            if self.filled == Self.hop {
                self.filled = 0
                self.changeFrame()
            }
        }
    }

    private func changeFrame() {
        let kept = Self.frameLength - Self.hop
        self.frame.update(from: self.frame + Self.hop, count: kept)
        self.sum.update(from: self.sum + Self.hop, count: kept)
        (self.frame + kept).update(from: self.incoming, count: Self.hop)
        (self.sum + kept).update(repeating: 0, count: Self.hop)

        vDSP_vmul(self.frame, 1, Self.window, 1, self.time, 1, vDSP_Length(Self.frameLength))
        (self.time + Self.frameLength).update(repeating: 0, count: Self.size - Self.frameLength)
        Self.fourier.forward(self.time, real: self.real, imaginary: self.imaginary)
        for bin in 0..<Self.bins {
            self.magnitude[bin] = (self.real[bin] * self.real[bin] + self.imaginary[bin] * self.imaginary[bin]).squareRoot() + 1e-7
        }
        let (target, ratio) = self.followPitch()
        self.findOutline()
        self.movePitch(by: ratio)
        // The fine structure gets the outline of the new voice.
        for bin in 0..<Self.bins {
            let place = target.source[bin], low = min(Self.bins - 2, Int(place))
            let level = self.outline[low] + (place - Float(low)) * (self.outline[low + 1] - self.outline[low])
            self.scratch[bin] = level + target.tilt[bin]
        }
        var count = Int32(Self.bins)
        vvexpf(self.nextPhase, self.scratch, &count)
        for bin in 0..<Self.bins {
            self.outputReal[bin] *= self.nextPhase[bin]
            self.outputImaginary[bin] *= self.nextPhase[bin]
        }
        Self.fourier.inverse(self.outputReal, self.outputImaginary, into: self.time)
        for index in 0..<Self.frameLength { self.sum[index] += self.time[index] * Self.window[index] / Self.overlap }
        for index in 0..<Self.hop { self.outgoing[index] = self.sum[index]; self.source[index] = self.frame[index] }
    }

    /// The pitch of the frame, the register of the voice over about a second, and how far to move it.
    private func followPitch() -> (Target, Float) {
        var energy: Float = 0
        for index in 0..<Self.frameLength { energy += self.frame[index] * self.frame[index] }
        var found: Float?
        // About -80 dB: a distant voice is quiet, and its pitch is as personal.
        if energy > 1e-8 * Float(Self.frameLength) {
            // Autocorrelation of the sound below 900 Hz, corrected for the window.
            for bin in 0..<Self.bins {
                self.scratch[bin] = bin <= 58 ? self.magnitude[bin] * self.magnitude[bin] * (bin > 50 ? 0.5 : 1) : 0
            }
            Self.fourier.inverse(self.scratch, nil, into: self.time)
            let whole = self.time[0] / Self.windowCorrelation[0]
            var best = 0, bestScore = -Float.infinity
            for lag in Self.pitchLags {
                var score = self.time[lag] / Self.windowCorrelation[lag] / whole - 0.000_25 * Float(lag)
                // A voice seldom jumps: a pitch close to the last one is a little more likely.
                if self.lastLag > 0 {
                    let step = Float(lag - self.lastLag) / (0.12 * Float(self.lastLag))
                    score += 0.06 / (1 + step * step)
                }
                if score > bestScore { best = lag; bestScore = score }
            }
            if self.time[best] / Self.windowCorrelation[best] / whole > (self.lastLag > 0 ? 0.5 : 0.6) {
                found = log(Self.rate / Float(best))
                self.lastLag = best
            }
        }
        guard let pitch = found ?? self.meanLogPitch else {
            // No pitch was heard yet. A whisper or a first breath must not pass as it is.
            self.lastLag = 0
            return (self.up, Self.unknownVoice)
        }
        if found == nil { self.lastLag = 0 }
        let mean = self.meanLogPitch.map { $0 + 0.008 * (pitch - $0) } ?? pitch
        self.meanLogPitch = mean
        // A voice near the middle keeps its direction until it is clearly on the other side.
        let hertz = exp(mean)
        let raises = self.raises.map { $0 ? hertz <= 178 : hertz < 145 } ?? (hertz < 160)
        self.raises = raises
        let target = raises ? self.up : self.down
        // Seven tenths of the melody stay.
        let change = target.logPitch - mean - 0.3 * (pitch - mean)
        return (target, exp(min(0.6, max(-0.55, change))))
    }

    /// The smooth outline of the spectrum, drawn over its peaks.
    private func findOutline() {
        var count = Int32(Self.bins)
        vvlogf(self.logMagnitude, self.magnitude, &count)
        for bin in 0..<Self.bins { self.scratch[bin] = self.logMagnitude[bin] }
        for _ in 0..<2 {
            Self.fourier.inverse(self.scratch, nil, into: self.time)
            for index in 1..<Self.lifter { self.time[index] *= 2 }
            (self.time + Self.lifter).update(repeating: 0, count: Self.size - Self.lifter)
            Self.fourier.forward(self.time, real: self.outline, imaginary: self.nextPhase)
            for bin in 0..<Self.bins { self.scratch[bin] = max(self.logMagnitude[bin], self.outline[bin]) }
        }
    }

    /// Moves every spectral peak with its surroundings. Writes the result without an outline.
    private func movePitch(by ratio: Float) {
        for bin in 0..<Self.bins { self.scratch[bin] = -self.outline[bin] }
        var count = Int32(Self.bins)
        vvexpf(self.nextPhase, self.scratch, &count)
        for bin in 0..<Self.bins {
            self.real[bin] *= self.nextPhase[bin]
            self.imaginary[bin] *= self.nextPhase[bin]
            self.outputReal[bin] = 0
            self.outputImaginary[bin] = 0
        }
        self.peaks.removeAll(keepingCapacity: true)
        if abs(ratio - 1) > 1e-3 {
            for bin in 2..<(Self.bins - 2) where self.magnitude[bin] > self.magnitude[bin - 1]
                && self.magnitude[bin] >= self.magnitude[bin + 1] && self.magnitude[bin] > self.magnitude[bin - 2]
                && self.magnitude[bin] >= self.magnitude[bin + 2] { self.peaks.append(bin) }
        }
        var begin = 0
        for (index, peak) in self.peaks.enumerated() {
            let end = index + 1 < self.peaks.count ? (peak + self.peaks[index + 1]) / 2 + 1 : Self.bins
            let (left, middle, right) = (self.logMagnitude[peak - 1], self.logMagnitude[peak], self.logMagnitude[peak + 1])
            let bend = left - 2 * middle + right
            let place = Float(peak) + (bend < -1e-6 ? 0.5 * (left - right) / bend : 0)
            let move = (ratio - 1) * place, whole = Int(move.rounded())
            let turned = self.phase[peak] + 2 * .pi * move * Float(Self.hop) / Float(Self.size)
            let angle = turned.truncatingRemainder(dividingBy: 2 * .pi)
            self.turn(begin..<end, by: whole, angle: angle)
            for bin in begin..<end { self.nextPhase[bin] = angle }
            begin = end
        }
        if self.peaks.isEmpty {
            for bin in 0..<Self.bins { self.turn(bin..<bin + 1, by: 0, angle: self.phase[bin]) }
            return
        }
        for bin in 0..<Self.bins { self.phase[bin] = self.nextPhase[bin] }
        // A lowered voice leaves the top empty. The hiss that was there stays.
        if ratio < 1 {
            for bin in max(0, Int(Float(Self.bins - 1) * ratio) - 4)..<Self.bins {
                self.outputReal[bin] = 0
                self.outputImaginary[bin] = 0
                self.turn(bin..<bin + 1, by: 0, angle: self.phase[bin])
            }
        }
    }

    private func turn(_ range: Range<Int>, by move: Int, angle: Float) {
        let (cosine, sine) = (cos(angle), sin(angle))
        for bin in range {
            let place = bin + move
            guard (0..<Self.bins).contains(place) else { continue }
            self.outputReal[place] += self.real[bin] * cosine - self.imaginary[bin] * sine
            self.outputImaginary[place] += self.real[bin] * sine + self.imaginary[bin] * cosine
        }
    }

    /// SplitMix64. Small, and the same everywhere for the same seed.
    private struct Generator {
        var state: UInt64
        mutating func unit() -> Float {
            self.state &+= 0x9E37_79B9_7F4A_7C15
            var value = self.state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return Float((value ^ (value >> 31)) >> 40) / Float(1 << 24)
        }
    }

    private final class Memory {
        private let base: UnsafeMutablePointer<Float>
        private let count: Int
        private var taken = 0

        init(count: Int) {
            self.base = .allocate(capacity: count)
            self.base.initialize(repeating: 0, count: count)
            self.count = count
        }

        deinit { self.base.deallocate() }

        func take(_ length: Int) -> UnsafeMutablePointer<Float> {
            precondition(self.taken + length <= self.count)
            defer { self.taken += length }
            return self.base + self.taken
        }

        func clear() { self.base.update(repeating: 0, count: self.count) }
    }

    /// A real Fourier transform with the usual scale. The setup is only read after it was made.
    private final class Fourier: @unchecked Sendable {
        private let setup: FFTSetup
        private let log2n: vDSP_Length
        private let half: Int

        init(log2n: vDSP_Length) {
            guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { preconditionFailure("No memory for a transform of \(1 << log2n) samples") }
            self.setup = setup
            self.log2n = log2n
            self.half = 1 << (Int(log2n) - 1)
        }

        deinit { vDSP_destroy_fftsetup(self.setup) }

        func forward(_ input: UnsafeMutablePointer<Float>, real: UnsafeMutablePointer<Float>, imaginary: UnsafeMutablePointer<Float>) {
            var split = DSPSplitComplex(realp: real, imagp: imaginary)
            input.withMemoryRebound(to: DSPComplex.self, capacity: self.half) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(self.half)) }
            vDSP_fft_zrip(self.setup, &split, 1, self.log2n, FFTDirection(kFFTDirection_Forward))
            var scale: Float = 0.5
            vDSP_vsmul(real, 1, &scale, real, 1, vDSP_Length(self.half))
            vDSP_vsmul(imaginary, 1, &scale, imaginary, 1, vDSP_Length(self.half))
            (real[self.half], imaginary[self.half], imaginary[0]) = (imaginary[0], 0, 0)
        }

        /// Without an imaginary part the spectrum is real, as that of a correlation or of a smooth outline.
        func inverse(_ real: UnsafeMutablePointer<Float>, _ imaginary: UnsafeMutablePointer<Float>?, into output: UnsafeMutablePointer<Float>) {
            withUnsafeTemporaryAllocation(of: Float.self, capacity: 2 * self.half) { space in
                guard let left = space.baseAddress else { return }
                let right = left + self.half
                left.initialize(from: real, count: self.half)
                if let imaginary { right.initialize(from: imaginary, count: self.half) } else { right.initialize(repeating: 0, count: self.half) }
                right[0] = real[self.half]
                var split = DSPSplitComplex(realp: left, imagp: right)
                vDSP_fft_zrip(self.setup, &split, 1, self.log2n, FFTDirection(kFFTDirection_Inverse))
                output.withMemoryRebound(to: DSPComplex.self, capacity: self.half) { vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(self.half)) }
                var scale = 1 / Float(2 * self.half)
                vDSP_vsmul(output, 1, &scale, output, 1, vDSP_Length(2 * self.half))
            }
        }
    }
}

/// Changes the voice in captured packets and gives every packet back with the time it came with.
///
/// The mask answers `MeetingVoiceMask.delay` samples late, so a packet waits here until all of its own
/// sound has come out. Across a pause, lost input or another producer nothing is carried over: what is
/// left before the cut comes out first and the mask starts anew.
nonisolated final class MeetingMaskedPackets {
    struct Packet {
        let sample: CMSampleBuffer
        let producerEpoch: UInt64
        let isPaused: Bool
    }

    private let mask: MeetingVoiceMask
    private var waiting: [Packet] = []
    private var ready: [Float] = []
    /// What the mask still gives back from before the first sample.
    private var early = MeetingVoiceMask.delay

    init(mask: MeetingVoiceMask) { self.mask = mask }

    /// Packets that are complete now, and why others were lost. A packet that cannot be changed is never returned as it was.
    func push(_ packet: Packet) -> (finished: [Packet], failures: [Error]) {
        var (finished, failures) = self.waiting.last.map { Self.follows(packet, $0) } == false ? self.finish() : ([], [])
        do {
            self.change(try Self.samples(of: packet.sample))
            self.waiting.append(packet)
            self.takeFinished(&finished, &failures)
        } catch {
            let rest = self.finish()
            finished += rest.finished
            failures += rest.failures + [error]
        }
        return (finished, failures)
    }

    /// The end of the sound, or a cut in it: whatever still waits comes out.
    func finish() -> (finished: [Packet], failures: [Error]) {
        defer {
            self.mask.reset()
            self.waiting = []; self.ready = []; self.early = MeetingVoiceMask.delay
        }
        var finished: [Packet] = [], failures: [Error] = []
        guard !self.waiting.isEmpty else { return (finished, failures) }
        self.change([Float](repeating: 0, count: MeetingVoiceMask.delay))
        self.takeFinished(&finished, &failures)
        return (finished, failures)
    }

    private func change(_ input: [Float]) {
        var samples = input
        samples.withUnsafeMutableBufferPointer { self.mask.process($0) }
        let skipped = min(self.early, samples.count)
        self.early -= skipped
        self.ready.append(contentsOf: samples[skipped...])
    }

    private func takeFinished(_ finished: inout [Packet], _ failures: inout [Error]) {
        while let packet = self.waiting.first, case let count = CMSampleBufferGetNumSamples(packet.sample), self.ready.count >= count {
            self.waiting.removeFirst()
            defer { self.ready.removeFirst(count) }
            // The same format, time and clock, with other samples.
            guard let copy = MeetingCapturePauseGate.silentCopy(of: packet.sample), let block = CMSampleBufferGetDataBuffer(copy),
                  self.ready.withUnsafeBytes({ bytes in
                      bytes.baseAddress.map {
                          CMBlockBufferReplaceDataBytes(with: $0, blockBuffer: block, offsetIntoDestination: 0,
                                                        dataLength: count * MemoryLayout<Float>.size)
                      }
                  }) == noErr
            else {
                failures.append(MeetingPCMSinkError.invalidSampleBuffer("The changed voice could not be stored."))
                continue
            }
            finished.append(.init(sample: copy, producerEpoch: packet.producerEpoch, isPaused: packet.isPaused))
        }
    }

    private static func samples(of sample: CMSampleBuffer) throws -> [Float] {
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32,
              asbd.mSampleRate == 16_000, asbd.mChannelsPerFrame == 1
        else { throw MeetingPCMSinkError.unsupportedClientFormat("Voice masking requires 16 kHz mono PCM.") }
        let packed = try MeetingAudioFilePCMChunkSink.AudioList(sampleBuffer: sample)
            .interleavedFloat32(frames: CMSampleBufferGetNumSamples(sample), channels: 1, inputASBD: asbd)
        return packed.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    /// Whether the sound goes on from one packet to the next without a cut.
    private static func follows(_ next: Packet, _ previous: Packet) -> Bool {
        guard next.producerEpoch == previous.producerEpoch, next.isPaused == previous.isPaused else { return false }
        let before = MeetingCaptureClockMetadata.read(from: previous.sample), after = MeetingCaptureClockMetadata.read(from: next.sample)
        guard before?.clockID == after?.clockID, before?.sourceID == after?.sourceID, before?.producerEpoch == after?.producerEpoch,
              after?.mapping.spans.first?.discontinuityBefore != true else { return false }
        let start = CMSampleBufferGetPresentationTimeStamp(previous.sample)
        let end = before?.mapping.spans.last.map { CMTime(value: $0.hostEnd.value, timescale: $0.hostEnd.timescale) }
            ?? start + CMTime(value: CMTimeValue(CMSampleBufferGetNumSamples(previous.sample)), timescale: 16_000)
        let gap = CMSampleBufferGetPresentationTimeStamp(next.sample) - end
        return gap.isNumeric && CMTimeAbsoluteValue(gap) <= CMTime(value: 1, timescale: 1_000_000)
    }
}
