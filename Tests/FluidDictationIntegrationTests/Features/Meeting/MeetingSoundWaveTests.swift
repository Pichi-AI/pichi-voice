@preconcurrency import AVFoundation
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the picture of a recording's sound, and the line on it that moves through the recording.
@MainActor
final class MeetingSoundWaveTests: XCTestCase {
    private func power(_ decibels: Float) -> Float { pow(10, decibels / 10) }

    // MARK: - The picture

    func testBarsShowWhereSomebodySpeaks() {
        let speech = self.power(-25), softer = self.power(-32), silence = self.power(-70)
        let wave = MeetingSoundWave(duration: 8, powers: [speech, silence, softer, nil].flatMap { Array(repeating: $0, count: 40) })
        let bars = wave.bars(40)
        XCTAssertEqual(bars[5], 1, accuracy: 0.01)
        XCTAssertEqual(bars[15], 0, accuracy: 0.01)
        XCTAssertTrue((0.4...0.9).contains(bars[25]), "\(bars)")
        XCTAssertEqual(bars[35], 0, "Nothing was recorded there, or it is not read yet")
        // The same conversation far from the microphone looks the same.
        let quiet = MeetingSoundWave(duration: 8, powers: wave.powers.map { $0.map { $0 / 100 } })
        for (bar, other) in zip(bars, quiet.bars(40)) { XCTAssertEqual(bar, other, accuracy: 0.05) }
    }

    func testPartlyReadBarsAverageOnlyTheKnownSamples() {
        let quiet = self.power(-60), speech = self.power(-22), soft = self.power(-31)
        let partial = MeetingSoundWave(duration: 12, powers: [
            quiet, nil, quiet, speech, speech, speech, nil, soft, nil, nil, nil, nil,
            speech, nil, speech, soft, 0, soft, nil, quiet, nil, speech, nil, nil,
        ])
        let complete = MeetingSoundWave(duration: 12, powers: [quiet, speech, soft, nil, speech, (soft + soft) / 3, quiet, speech])
        XCTAssertEqual(partial.bars(8), complete.bars(8))
        XCTAssertGreaterThan(partial.bars(8)[2], partial.bars(8)[5], "Recorded silence counts, a gap does not")
        XCTAssertEqual(MeetingSoundWave(duration: 1, powers: []).bars(3), [0, 0, 0])
    }

    func testNoiseAndNothingStayFlatAtAnyWidth() {
        XCTAssertEqual(MeetingSoundWave(duration: 5).bars(3), [0, 0, 0])
        XCTAssertEqual(MeetingSoundWave(duration: 5, powers: [0, 0, 0, 0]).bars(2), [0, 0])
        XCTAssertEqual(MeetingSoundWave(duration: 5).bars(0), [])
        // A page can be wider than the picture has steps.
        XCTAssertEqual(MeetingSoundWave(duration: 5, powers: [self.power(-20), self.power(-70)]).bars(6).count, 6)
    }

    /// Six seconds with silence in the middle. The right channel of a call can be the only one that is heard.
    private func file(channels: Int = 1, seconds: Int = 6, compressed: Bool = false) throws -> URL {
        let directory = PichiMeetingUIFixtures.temporaryDirectory("MeetingSoundWaveTests")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(compressed ? "sound.m4a" : "sound.caf"), frames = seconds * 16_000
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: AVAudioChannelCount(channels)))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))), samples = try XCTUnwrap(buffer.floatChannelData)
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<channels {
            for frame in 0..<frames { samples[channel][frame] = channel < channels - 1 || (32_000..<64_000).contains(frame) ? 0 : 0.2 * sin(Float(frame) * 0.2) }
        }
        let settings: [String: Any] = compressed ? [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: 32_000
        ] : format.settings
        try { try AVAudioFile(forWriting: url, settings: settings).write(from: buffer) }()
        return url
    }

    /// Two seconds of sound, two that were not recorded, two of silence, two of sound: each stands in its place.
    func testTheSoundIsReadIntoItsPlaceInTheRecording() async throws {
        for channels in [1, 2] {
            let wave = try await MeetingSoundWave.read(AVURLAsset(url: self.file(channels: channels)), stretches: [
                .init(position: 0, elapsed: 0, duration: 2), .init(position: 4, elapsed: 2, duration: 4),
            ], duration: 8) { _ in }
            XCTAssertTrue(wave.isComplete)
            XCTAssertEqual(wave.powers.count, MeetingSoundWave.steps)
            let quarter = MeetingSoundWave.steps / 4, loud = Float(0.02) / Float(channels)
            for (part, power) in [loud, nil, 0, loud].enumerated() {
                for index in [part * quarter + 5, part * quarter + quarter / 2, (part + 1) * quarter - 5] {
                    if let power {
                        XCTAssertEqual(try XCTUnwrap(wave.powers[index]), power, accuracy: loud / 5, "\(channels) \(index)")
                    } else {
                        XCTAssertNil(wave.powers[index], "\(channels) \(index)")
                    }
                }
            }
            XCTAssertEqual(wave.bars(4).map { ($0 * 10).rounded() / 10 }, [1, 0, 0, 1])
        }
    }

    func testAACReadFromInsideAPacketPreservesTheGapOnTheRecordingClock() async throws {
        let url = try self.file(compressed: true)
        let stretches = [
            MeetingSegmentPlaybackPlan.Stretch(position: 0, elapsed: 0.1235, duration: 0.8),
            .init(position: 1.2, elapsed: 0.9235, duration: 0.8),
        ]
        let wave = try await MeetingSoundWave.read(AVURLAsset(url: url), stretches: stretches, duration: 2) { _ in }
        XCTAssertTrue(wave.isComplete)
        XCTAssertGreaterThan(try XCTUnwrap(wave.powers[200]), 0)
        XCTAssertNil(wave.powers[480])
        XCTAssertGreaterThan(try XCTUnwrap(wave.powers[700]), 0)
    }

    private func mixedCall(voiceLength: TimeInterval, secondStart: TimeInterval) async throws -> AVMutableComposition {
        let sound = AVMutableComposition()
        for (rate, start) in [(16_000.0, 0.0), (48_000, secondStart)] {
            let directory = PichiMeetingUIFixtures.temporaryDirectory("MeetingSoundWaveTests")
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("voice.caf"), frames = Int(rate * voiceLength)
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
            buffer.frameLength = AVAudioFrameCount(frames)
            for frame in 0..<frames { buffer.floatChannelData?[0][frame] = Float(0.2 * sin(Double(frame) * 2 * .pi * 500 / rate)) }
            try { try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer) }()
            let asset = AVURLAsset(url: url), voice = try await asset.loadTracks(withMediaType: .audio)
            let track = try XCTUnwrap(sound.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
            let length = CMTime(seconds: voiceLength, preferredTimescale: 48_000)
            try track.insertTimeRange(.init(start: .zero, duration: length),
                                      of: XCTUnwrap(voice.first),
                                      at: CMTime(seconds: start, preferredTimescale: 48_000))
        }
        return sound
    }

    func testResamplerDelayAtTheEndOfAShortMixedCallIsNotAMissingInterval() async throws {
        let sound = try await self.mixedCall(voiceLength: 0.25, secondStart: 0.25)
        let wave = try await MeetingSoundWave.read(sound, stretches: [.init(position: 0, elapsed: 0, duration: 0.5)], duration: 0.5) { _ in }
        XCTAssertTrue(wave.isComplete)
        XCTAssertTrue(wave.powers.allSatisfy { $0 != nil })
    }

    func testRepeatedInternalGapsCannotBorrowTheResamplerTailAllowance() {
        for missing in [1, 6] {
            var interval = MeetingSoundWave.DecodedInterval(start: 0)
            for index in 0..<60 {
                interval.include(start: Double(index) / 10, frames: index == 59 ? 1600 : 1600 - missing, rate: 16_000)
            }
            XCTAssertFalse(interval.covers(end: 6, isMix: true, step: 6 / Double(MeetingSoundWave.steps)))
        }
    }

    /// One voice speaks for two seconds, then the other one, whose track has another rate. The picture has both.
    func testBothVoicesOfACallAreInThePicture() async throws {
        let sound = try await self.mixedCall(voiceLength: 2, secondStart: 4)
        let wave = try await MeetingSoundWave.read(sound, stretches: [.init(position: 0, elapsed: 0, duration: 6)], duration: 6) { _ in }
        XCTAssertTrue(wave.isComplete)
        let third = MeetingSoundWave.steps / 3
        for (part, power) in [Float(0.02), 0, 0.02].enumerated() {
            for index in [part * third + 10, part * third + third / 2, (part + 1) * third - 10] {
                XCTAssertEqual(try XCTUnwrap(wave.powers[index]), power, accuracy: 0.002, "step \(index)")
            }
        }
    }

    func testAReadingThatIsNoLongerWantedEnds() async throws {
        let url = try self.file(), stretches = (0..<5000).map { _ in MeetingSegmentPlaybackPlan.Stretch(position: 0, elapsed: 0, duration: 6) }
        let begun = self.expectation(description: "A first picture")
        begun.assertForOverFulfill = false
        let reading = Task { try await MeetingSoundWave.read(AVURLAsset(url: url), stretches: stretches, duration: 6) { _ in begun.fulfill() } }
        await self.fulfillment(of: [begun], timeout: 10)
        reading.cancel()
        do {
            _ = try await reading.value
            XCTFail("It was read to its end")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    }

    func testAPieceThatCannotBeReadLeavesThePictureUnfinished() async throws {
        let wave = try await MeetingSoundWave.read(AVURLAsset(url: self.file()), stretches: [
            .init(position: 0, elapsed: 0, duration: 2), .init(position: 2, elapsed: 2, duration: .nan),
        ], duration: 8) { _ in }
        XCTAssertFalse(wave.isComplete)
        XCTAssertNotNil(wave.powers[5], "The other pieces are shown")
    }

    func testEmptyOrShortReadsMustNotBeCachedAsComplete() async throws {
        let url = try self.file(seconds: 2)
        for start in [2.0, 1.0] {
            let wave = try await MeetingSoundWave.read(
                AVURLAsset(url: url), stretches: [.init(position: 0, elapsed: start, duration: 2)], duration: 2
            ) { _ in }
            XCTAssertFalse(wave.isComplete, "The reader reached EOF before the requested interval was covered")
            XCTAssertNil(wave.powers.last ?? nil)
            if start == 1 { XCTAssertNotNil(wave.powers[0], "The readable prefix must remain visible") }
        }
    }

    func testARecordingWithoutSoundIsFlat() async throws {
        let empty = try await MeetingSoundWave.read(AVMutableComposition(), stretches: [.init(position: 0, elapsed: 0, duration: 1)], duration: 1) { _ in }
        XCTAssertEqual(empty, MeetingSoundWave(duration: 1))
        XCTAssertFalse(empty.isComplete)
    }

    // MARK: - The line

    func testAPlaceOnThePictureIsAMomentOfTheRecording() {
        let line = MeetingSoundWaveLine(width: 210, duration: 100)
        for (seconds, place) in [(0, 5), (50, 105), (100, 205)] as [(Double, CGFloat)] {
            XCTAssertEqual(line.place(of: seconds), place, accuracy: 0.001)
            XCTAssertEqual(line.seconds(at: place), seconds, accuracy: 0.001)
        }
        XCTAssertEqual(line.seconds(at: -40), 0)
        XCTAssertEqual(line.seconds(at: 900), 100)
        XCTAssertEqual(line.place(of: 200), 205)
        XCTAssertEqual(MeetingSoundWaveLine(width: 210, duration: 0).place(of: 3), 5)
        for (from, isBack, to) in [(20, true, 15), (20, false, 25), (2, true, 0), (98, false, 100)] as [(Double, Bool, Double)] {
            XCTAssertEqual(MeetingSoundWaveLine.seconds(from, isBack: isBack, of: 100), to)
        }
        XCTAssertEqual(MeetingSoundWaveLine(width: 3, duration: 100).seconds(at: 2), 0)
    }

    private final class Model: ObservableObject {
        @Published var position = 20.0
        @Published var held: Double?
        var sought: [Double] = []
    }

    private struct Page: View {
        @ObservedObject var model: Model

        var body: some View {
            MeetingSoundWaveSlider(wave: nil, position: self.model.held ?? self.model.position, duration: 100, isPlaying: false, label: "Recording position",
                                   value: "\(Int(self.model.held ?? self.model.position))", hold: { self.model.held = $0 },
                                   seek: { self.model.sought.append($0); self.model.position = $0 })
                .frame(width: 410)
        }
    }

    func testTheLineIsMovedByThePointerAndByAssistiveTechnologies() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let model = Model(), host = PichiMeetingUIHost(Page(model: model), size: NSSize(width: 450, height: 120))
        defer { host.close() }
        await host.settle()
        // The picture is 410 wide in the middle of the window, with 5 left free at each end.
        func point(_ seconds: Double) -> NSPoint { NSPoint(x: 20 + 5 + 4 * seconds, y: 60) }
        host.click(point(70), throughApplication: true)
        await host.settle(timeout: 2) { model.sought.count == 1 }
        XCTAssertEqual(try XCTUnwrap(model.sought.first), 70, accuracy: 0.5, "A click goes there")
        XCTAssertNil(model.held)

        host.drag(from: point(70), to: point(30))
        await host.settle(timeout: 2) { model.sought.count == 2 }
        XCTAssertEqual(model.sought.count, 2, "The sound moves once, when the line is let go")
        XCTAssertEqual(try XCTUnwrap(model.sought.last), 30, accuracy: 0.5)
        XCTAssertNil(model.held)

        let slider = try XCTUnwrap(AccessibilityTree.elements(labelled: "Recording position", under: host.view).first, host.dump())
        AccessibilityTree.change(slider, by: 1)
        await host.settle(timeout: 2) { model.sought.count == 3 }
        XCTAssertGreaterThan(try XCTUnwrap(model.sought.last), 30)
    }
}
