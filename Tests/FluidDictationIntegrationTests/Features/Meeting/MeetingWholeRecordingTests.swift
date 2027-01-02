@preconcurrency import AVFoundation
@testable import FluidVoice_Debug
import CoreMedia
import os
import SwiftUI
import XCTest

/// Pichi: a meeting on the Mac is listened to from any place to its end, with the microphone and the sound of the call
/// together. Sounds and words are invented.
@MainActor
final class MeetingWholeRecordingTests: XCTestCase {
    private typealias Plan = MeetingSegmentPlaybackPlan
    private var folder = FileManager.default.temporaryDirectory

    override func setUp() async throws {
        try await super.setUp()
        self.folder = PichiMeetingUIFixtures.temporaryDirectory("MeetingWholeRecordingTests")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: self.folder)
        try await super.tearDown()
    }

    // MARK: - Which paragraph is being said

    func testAParagraphStaysTheOneBeingSaidWhileAnotherVoiceFallsIn() {
        let long = UUID(), short = UUID(), last = UUID()
        let places: [Plan.Place] = [.init(segmentID: long, start: 1, end: 10), .init(segmentID: short, start: 4, end: 5), .init(segmentID: last, start: 12, end: 15)]
        func place(_ position: Double, keeping current: UUID? = nil) -> UUID? { Plan.place(at: position, in: places, keeping: current) }
        XCTAssertEqual(place(0), long, "Before the first word")
        XCTAssertEqual(place(4.5, keeping: long), long, "A short word of another person moves nothing")
        XCTAssertEqual(place(4.5, keeping: short), short, "Whoever chose the short one stays with it")
        XCTAssertEqual(place(4.5), short, "Without a paragraph before, the last one to begin")
        XCTAssertEqual(place(5.5, keeping: short), long, "The other one is still being said")
        XCTAssertEqual(place(11, keeping: long), long, "A silence keeps the last voice")
        XCTAssertEqual(place(11, keeping: short), long)
        XCTAssertEqual(place(12, keeping: long), last)
        XCTAssertEqual(place(2, keeping: last), long, "Back on the slider")
        XCTAssertEqual(place(99, keeping: last), last)
        XCTAssertNil(Plan.place(at: 1, in: [], keeping: nil))

        // The iPhone records one track, where a paragraph lasts until the next one.
        let single: [Plan.Place] = [.init(segmentID: long, start: 1), .init(segmentID: short, start: 4)]
        XCTAssertEqual([0, 1, 3.9, 4, 50].map { Plan.place(at: $0, in: single, keeping: long) }, [long, long, long, short, short])
    }

    func testFollowingARecordingRespectsSeeksVoiceChangesAndTheExactNextBoundary() {
        let long = UUID(), short = UUID(), last = UUID()
        var timeline = Plan.Timeline([])
        XCTAssertNil(timeline.place(at: 0, keeping: nil))
        // The transcript can group a speaker's paragraphs out of time order.
        timeline = .init([.init(segmentID: long, start: 1, end: 10),
                          .init(segmentID: last, start: 12, end: 15),
                          .init(segmentID: short, start: 4, end: 5)])
        XCTAssertEqual(timeline.place(at: 4, keeping: long), long)
        XCTAssertEqual(timeline.place(at: 4.2, keeping: long), long)
        XCTAssertEqual(timeline.place(at: 4.2, keeping: short), short, "A click on the other voice")
        XCTAssertEqual(timeline.place(at: 4.8, keeping: short), short)
        XCTAssertEqual(timeline.place(at: 5, keeping: short), long, "The shorter voice ended")
        XCTAssertEqual(timeline.place(at: 11, keeping: long), long, "Silence")
        XCTAssertEqual(timeline.place(at: 12, keeping: long), last)
        XCTAssertEqual(timeline.place(at: 4, keeping: last), short, "Seeking back restores the last voice to begin")
        timeline = .init([.init(segmentID: long, start: 1), .init(segmentID: short, start: 4), .init(segmentID: last, start: 4)])
        XCTAssertEqual(timeline.place(at: 0, keeping: nil), long)
        XCTAssertEqual(timeline.place(at: 3.99, keeping: long), long)
        XCTAssertEqual(timeline.place(at: 4, keeping: long), last, "A simultaneous start without end times")
        XCTAssertEqual(timeline.place(at: 50, keeping: last), last)
        XCTAssertEqual(timeline.place(at: 1, keeping: last), long, "Seeking back from the last word")
    }

    /// Thirty ticks a second at three places in an hour of speech. Compare every answer, never gate on timing.
    func testFollowingLongRecordingsMatchesLookingUpEveryTick() {
        let clock = ContinuousClock()
        let times = [900, 1_800, 2_700].flatMap { start in (0..<180).map { Double(start) + Double($0) / 30 } }
        for withEnds in [false, true] {
            let places: [Plan.Place] = (0..<720).map { index in
                let start = Double(index * 5)
                return .init(segmentID: UUID(), start: start, end: withEnds ? start + (index.isMultiple(of: 2) ? 6 : 4.5) : nil)
            }
            var expected = [UUID?](), observed = [UUID?]()
            let uncached = clock.measure {
                var current: UUID?
                for time in times {
                    current = Plan.place(at: time, in: places, keeping: current)
                    expected.append(current)
                }
            }
            let cached = clock.measure {
                var timeline = Plan.Timeline(places), current: UUID?
                for time in times {
                    current = timeline.place(at: time, keeping: current)
                    observed.append(current)
                }
            }
            XCTAssertEqual(observed, expected)
            print("PLAYBACK_LOOKUP withEnds=\(withEnds) ticks=\(times.count) uncached=\(uncached) cached=\(cached)")
        }
    }

    func testAParagraphKnowsWhetherItIsBeingSaid() throws {
        func word(_ text: String, _ start: Double, _ end: Double) -> MeetingTranscriptSegment {
            .init(id: UUID(), start: .init(value: Int64(start * 1000), timescale: 1000), end: .init(value: Int64(end * 1000), timescale: 1000),
                  sourceTrackID: UUID(), speakerID: nil, text: text, revision: 0, status: .final, overlap: .none, completeness: .complete)
        }
        let paragraph = MeetingTranscriptExporter.DisplayParagraph(segments: [word("Agreed", 3, 3.5), word("tomorrow", 3.5, 4)])
        let words = MeetingSpokenWords(paragraph)
        XCTAssertEqual([2.8, 2.95, 3.9, 4].map(words.isSaid), [false, true, true, false])
        XCTAssertFalse(MeetingSpokenWords(.init(segments: [word("", 1, 2)])).isSaid(at: 1.5))
        let places = MeetingSpokenWords.places(of: [paragraph], withEnds: true)
        XCTAssertEqual(places.first?.end ?? 0, 4, accuracy: 0.001)
        XCTAssertEqual(places.first?.start ?? 0, 2.89, accuracy: 0.001)
        XCTAssertNil(MeetingSpokenWords.places(of: [paragraph]).first?.end)
    }

    // MARK: - The pieces

    private func slice(_ name: String, _ start: Double, _ end: Double, at position: Double, lasting duration: Double? = nil) -> Plan.Slice {
        .init(source: .init(url: URL(fileURLWithPath: "/\(name)"), track: nil), start: start, end: end, position: position, duration: duration ?? end - start)
    }

    func testMeasuredPiecesOfAFilePlayAsOneUntilTheyAreASampleOff() {
        let steady = (0..<100).map { self.slice("a", Double($0) * 0.03, Double($0 + 1) * 0.03, at: 5 + Double($0) * 0.03) }
        let joined = Plan.joined(steady.reversed())
        XCTAssertEqual(joined.count, 1)
        XCTAssertEqual(joined[0].end, 3, accuracy: 1e-9)
        XCTAssertEqual(joined[0].duration, 3, accuracy: 1e-9)

        // A clock that runs a little slower is followed in steps, and nothing is lost between them.
        let slow = (0..<100).map { self.slice("a", Double($0) * 0.03, Double($0 + 1) * 0.03, at: Double($0) * 0.030005, lasting: 0.030005) }
        let steps = Plan.joined(slow)
        XCTAssertTrue((2..<100).contains(steps.count), "\(steps.count)")
        for (one, next) in zip(steps, steps.dropFirst()) {
            XCTAssertEqual(one.end, next.start, accuracy: 1e-9)
            XCTAssertEqual(one.position + one.duration, next.position, accuracy: 1e-9)
        }
        XCTAssertEqual(Plan.joined([self.slice("a", 0, 1, at: 0), self.slice("b", 0, 1, at: 1), self.slice("b", 1, 2, at: 4)]).count, 3)
        // Files that overlap: what was heard already is not heard twice.
        let late = Plan.joined([self.slice("a", 0, 2, at: 0), self.slice("b", 0, 2, at: 1.5), self.slice("c", 0, 0.5, at: 2)])
        XCTAssertEqual(late, [self.slice("a", 0, 2, at: 0), self.slice("b", 0.5, 2, at: 2)])
    }

    func testOnlyTimeWithoutAnyVoiceIsPassedOver() {
        let stretches = Plan.stretches(of: [[self.slice("a", 0, 2, at: 1), self.slice("a", 2, 3, at: 9)], [self.slice("b", 0, 4, at: 2.5), self.slice("b", 4, 5, at: 9.2)]])
        XCTAssertEqual(stretches, [.init(position: 1, elapsed: 0, duration: 5.5), .init(position: 9, elapsed: 5.5, duration: stretches.last?.duration ?? 0)])
        XCTAssertEqual(stretches.last?.duration ?? 0, 1.2, accuracy: 1e-9)
        XCTAssertEqual(Plan.stretches(of: []), [])
    }

    // MARK: - The mix

    private func tone(_ path: String, _ frequency: Double, _ seconds: Double, rate: Double = 16_000, level: Double = 0.3) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let file = try AVAudioFile(forWriting: self.folder.appendingPathComponent(path), settings: format.settings)
        let count = AVAudioFrameCount((seconds * rate).rounded()), buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
        buffer.frameLength = count
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<Int(count) { channel[index] = Float(sin(Double(index) * 2 * .pi * frequency / rate) * level) }
        try file.write(from: buffer)
    }

    private func chunk(_ path: String, _ sequence: Int = 0, from start: Double, to end: Double) -> MeetingAudioChunk {
        .init(id: UUID(), sequence: sequence, relativeFilePath: path, presentationStart: .init(value: Int64(start * 1000), timescale: 1000),
              presentationEnd: .init(value: Int64(end * 1000), timescale: 1000), discontinuities: [], sha256: "synthetic", byteCount: 128, finalizationState: .finalized)
    }

    private func track(_ kind: MeetingAudioTrackKind, _ chunks: [MeetingAudioChunk]) -> MeetingAudioTrack {
        .init(id: UUID(), kind: kind, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic", format: nil,
              timebase: PichiMeetingUIFixtures.timebase, health: .waiting, chunks: chunks)
    }

    private func session(_ tracks: [MeetingAudioTrack]) -> MeetingSession {
        var session = PichiMeetingUIFixtures.session("Synthetic", state: .completed)
        session.audioTracks = tracks
        return session
    }

    /// What the player gives out, all tracks with their volumes.
    private func heard(_ sound: MeetingPlaybackSound) throws -> [Float] { try self.heard(sound.composition, mix: sound.mix) }

    private func heard(_ sound: AVAsset, mix: AVAudioMix? = nil) throws -> [Float] {
        let reader = try AVAssetReader(asset: sound)
        let output = AVAssetReaderAudioMixOutput(audioTracks: sound.tracks(withMediaType: .audio), audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        output.audioMix = mix
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            samples += try block.dataBytes().withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        XCTAssertEqual(reader.status, .completed)
        return samples
    }

    /// How loud a tone is between two moments, its amplitude.
    private func level(_ frequency: Double, in samples: [Float], from start: Double, to end: Double) -> Double {
        let range = Int(start * 16_000)..<min(samples.count, Int(end * 16_000))
        guard !range.isEmpty else { return 0 }
        var real = 0.0, imaginary = 0.0
        for index in range {
            let phase = Double(index) * 2 * .pi * frequency / 16_000
            real += Double(samples[index]) * cos(phase)
            imaginary += Double(samples[index]) * sin(phase)
        }
        return hypot(real, imaginary) / Double(range.count) * 2
    }

    func testBothVoicesAreHeardTogetherEachInItsTime() async throws {
        try self.tone("mic-0.caf", 440, 1)
        try self.tone("mic-1.caf", 880, 1)
        // The sound of a call has another rate than the microphone.
        try self.tone("call-0.caf", 660, 1.5, rate: 48_000)
        try self.tone("call-1.caf", 550, 1.5, rate: 48_000)
        let microphone = self.track(.microphone, [self.chunk("mic-1.caf", 1, from: 6, to: 7), self.chunk("mic-0.caf", from: 0, to: 1)])
        let call = self.track(.applicationAudio, [self.chunk("call-0.caf", from: 0.5, to: 2), self.chunk("call-1.caf", 1, from: 6.5, to: 8)])
        let session = self.session([microphone, call])

        let sound = try await MeetingSegmentPlayback.wholeRecording(of: session, directory: self.folder)

        XCTAssertEqual(sound.stretches.map(\.position), [0, 6], "Four seconds that nobody recorded are passed over")
        XCTAssertEqual(sound.stretches.map(\.elapsed), [0, 2])
        XCTAssertEqual(sound.end, 8, accuracy: 0.001)
        XCTAssertEqual(Set(sound.tracks.keys), [microphone.id, call.id])
        XCTAssertEqual(Set(sound.tracks.values).count, 2)
        let played = try self.heard(sound)
        XCTAssertEqual(played.count, 64_000, accuracy: 20)
        let exported = self.folder.appendingPathComponent("shared")
        try FileManager.default.createDirectory(at: exported, withIntermediateDirectories: false)
        let shared = try await self.heard(AVURLAsset(url: MeetingAudioExporter.export(of: session, from: self.folder, into: exported)))
        for (frequency, start, end) in [(440.0, 0.0, 1.0), (660, 0.5, 2), (880, 6, 7), (550, 6.5, 8)] {
            let elapsed = Plan.elapsed(at: start, in: sound.stretches), length = end - start
            XCTAssertEqual(self.level(frequency, in: played, from: elapsed + 0.02, to: elapsed + length - 0.02), 0.15, accuracy: 0.01, "\(frequency)")
            XCTAssertEqual(self.level(frequency, in: shared, from: start + 0.05, to: end - 0.05), 0.15, accuracy: 0.02, "The shared file has the same mix, \(frequency)")
            for (from, to) in [(elapsed - 0.1, elapsed - 0.01), (elapsed + length + 0.01, elapsed + length + 0.1)] where from >= 0 && to <= 4 {
                XCTAssertLessThan(self.level(frequency, in: played, from: from, to: to), 0.03, "\(frequency) is heard at the wrong time")
            }
        }
    }

    /// A call as it is recorded: both voices in one file, each in a track of its own, with a second in which the
    /// microphone was away. The voices begin at different moments and have different rates.
    func testBothVoicesOfOneFileAreHeardAndSharedEachInItsTime() async throws {
        func record(_ kind: MeetingAudioTrackKind, _ writer: MeetingAudioChunkWriter, rate: Double, _ tones: [(tone: Double, tenths: Range<Int>)]) async throws {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)), frames = Int(rate) / 10
            for (tone, tenths) in tones {
                for tenth in tenths {
                    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
                    buffer.frameLength = AVAudioFrameCount(frames)
                    for frame in 0..<frames { buffer.floatChannelData?[0][frame] = Float(0.3 * sin(Double(tenth * frames + frame) * 2 * .pi * tone / rate)) }
                    let sample = try MeetingCapturePCMConverter.sampleBuffer(buffer: buffer, presentationTime: CMTime(value: CMTimeValue(tenth), timescale: 10), sampleRate: rate)
                    while !writer.enqueue(sample) { try await Task.sleep(for: .milliseconds(5)) }
                }
            }
        }
        var tracks: [MeetingAudioTrack] = []
        let writers = try [MeetingAudioTrackKind.microphone, .applicationAudio].map {
            try MeetingAudioChunkWriter(track: self.track($0, []), sessionDirectory: self.folder, chunkDuration: 60, eventHandler: { _ in })
        }
        try await record(.microphone, writers[0], rate: 16_000, [(440, 0..<20), (880, 30..<60)])
        try await record(.applicationAudio, writers[1], rate: 48_000, [(660, 5..<65)])
        for writer in writers { await tracks.append(writer.stop()) }
        XCTAssertEqual(Set(tracks.flatMap(\.chunks).map(\.relativeFilePath)), ["tracks/recording.mp4"])
        XCTAssertEqual(tracks.map(\.chunks.count), [2, 1], "A pause begins a new part, which is a mark in the same file")
        let session = self.session(tracks)

        let sound = try await MeetingSegmentPlayback.wholeRecording(of: session, directory: self.folder), played = try self.heard(sound)
        let shared = self.folder.appendingPathComponent("shared")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false)
        let copies = OSAllocatedUnfairLock(initialState: 0)
        let file = try await MeetingAudioExporter.export(of: session, from: self.folder, into: shared, copyItem: { copies.withLock { $0 += 1 }; try FileManager.default.copyItem(at: $0, to: $1) })
        let exported = try await self.heard(AVURLAsset(url: file))

        XCTAssertEqual(copies.withLock { $0 }, 1, "One file is copied once, not for each part")
        XCTAssertEqual(sound.stretches.map(\.position), [0])
        XCTAssertEqual(sound.end, 6.5, accuracy: 0.001)
        for (name, samples) in [("played", played), ("shared", exported)] {
            for (tone, start, end) in [(440.0, 0.0, 2.0), (880, 3, 6), (660, 0.5, 6.5)] {
                let quiet = stride(from: start + 0.05, to: end - 0.1, by: 0.05).filter { self.level(tone, in: samples, from: $0, to: $0 + 0.05) < 0.12 }
                XCTAssertEqual(quiet, [], "\(tone) is missing at these seconds, \(name)")
            }
            for (tone, start, end) in [(440.0, 2.05, 6.4), (880, 0.05, 2.95), (660, 0.05, 0.45), (880, 6.05, 6.4)] {
                XCTAssertLessThan(self.level(tone, in: samples, from: start, to: end), 0.01, "\(tone) is heard at the wrong time, \(name)")
            }
        }

        // A paragraph has the sound of its own voice only.
        var words = PichiMeetingUIFixtures.withTranscript(session, texts: ["Agreed"]).transcriptSegments[0]
        words.start = .init(value: 3500, timescale: 1000); words.end = .init(value: 5500, timescale: 1000)
        words.sourceTrackID = tracks[0].id
        let paragraph = try await self.heard(MeetingSegmentPlayback.paragraph(of: session, segment: words, directory: self.folder))
        XCTAssertEqual(Double(paragraph.count) / 16_000, 2, accuracy: 0.002)
        XCTAssertEqual(self.level(880, in: paragraph, from: 0.05, to: 1.95), 0.3, accuracy: 0.02)
        XCTAssertLessThan(self.level(660, in: paragraph, from: 0.05, to: 1.95), 0.01)
    }

    /// A recording of one voice is shared as it was compressed: the same sound from its first sample, without the recorder's marks.
    func testOneVoiceOfOneFileIsSharedWithoutEncodingItAgain() async throws {
        let writer = try MeetingAudioChunkWriter(track: self.track(.microphone, []), sessionDirectory: self.folder, chunkDuration: 2, eventHandler: { _ in })
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        for tenth in Array(0..<25) + Array(40..<60) {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
            buffer.frameLength = 1600
            for frame in 0..<1600 { buffer.floatChannelData?[0][frame] = Float(0.3 * sin(Double(tenth * 1600 + frame) * 2 * .pi * 440 / 16_000)) }
            let sample = try MeetingCapturePCMConverter.sampleBuffer(buffer: buffer, presentationTime: CMTime(value: CMTimeValue(tenth), timescale: 10), sampleRate: 16_000)
            while !writer.enqueue(sample) { try await Task.sleep(for: .milliseconds(5)) }
        }
        let track = await writer.stop(), session = self.session([track])
        XCTAssertEqual(track.chunks.count, 2, "A pause begins a new part")
        let original = self.folder.appendingPathComponent("tracks/recording.mp4")
        let (file, contents) = try MeetingRecordingLibrary.open(original)
        close(file)
        let number = try XCTUnwrap(track.chunks.first?.storedSound.place?.track)

        func share(_ session: MeetingSession, _ name: String) async throws -> (url: URL, copies: Int) {
            let folder = self.folder.appendingPathComponent(name), copies = OSAllocatedUnfairLock(initialState: 0)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let url = try await MeetingAudioExporter.export(of: session, from: self.folder, into: folder,
                                                            copyItem: { copies.withLock { $0 += 1 }; try FileManager.default.copyItem(at: $0, to: $1) })
            return (url, copies.withLock { $0 })
        }
        let shared = try await share(session, "shared")
        XCTAssertEqual(shared.copies, 0, "Nothing is laid out for an encoder")
        XCTAssertEqual(shared.url.pathExtension, "m4a")
        let bytes = try Data(contentsOf: shared.url)
        XCTAssertNil(bytes.range(of: Data("chunkID".utf8)), "The recorder's marks stay in the recording")
        let run = try XCTUnwrap(contents.runs[number]?.last)
        let (source, _) = try MeetingRecordingLibrary.open(original)
        defer { close(source) }
        let last = try XCTUnwrap(MeetingRecordingContents.bytes(source, run.offset, run.sizes.reduce(0) { $0 + Int($1) }))
        XCTAssertNotNil(bytes.range(of: last), "The compressed sound is the recorded one")

        let heard = try self.heard(AVURLAsset(url: shared.url)), recorded = try self.heard(AVURLAsset(url: original))
        XCTAssertEqual(Double(heard.count) / 16_000, 6, accuracy: 0.001)
        XCTAssertEqual(heard.count, recorded.count, accuracy: 1)
        XCTAssertLessThan(zip(heard, recorded).map { abs($0 - $1) }.max() ?? 1, 0.0001, "Every sample is in its place, the first ones too")

        // A part that the recording does not know any more stays out of the shared file.
        var shorter = session
        shorter.audioTracks[0].chunks.removeLast()
        let rest = try await share(shorter, "rest")
        XCTAssertGreaterThan(rest.copies, 0)
        let end = try XCTUnwrap(shorter.audioTracks[0].chunks.map(\.presentationEnd.seconds).max())
        XCTAssertEqual(Double(try self.heard(AVURLAsset(url: rest.url)).count) / 16_000, end, accuracy: 0.1)

        // Sound that lies elsewhere on the clock has to be moved.
        var moved = session
        for index in moved.audioTracks[0].chunks.indices where index > 0 {
            moved.audioTracks[0].chunks[index].presentationStart.value += Int64(moved.audioTracks[0].chunks[index].presentationStart.timescale)
            moved.audioTracks[0].chunks[index].presentationEnd.value += Int64(moved.audioTracks[0].chunks[index].presentationEnd.timescale)
        }
        let later = try await share(moved, "later")
        XCTAssertGreaterThan(later.copies, 0)
    }

    /// Every device has a clock of its own. The voices stay together to the end, and no piece is lost at a joint.
    func testVoicesOfDifferentClocksStayTogether() async throws {
        func host(_ nanoseconds: Int64) -> MeetingMediaTime { .init(value: nanoseconds, timescale: 1_000_000_000) }
        func measured(_ path: String, tone: Double, drift: Int64) throws -> [MeetingAudioChunk] {
            var end: Int64 = 10_000_000_000
            return try (0..<2).map { file in
                let path = "\(path)-\(file).caf"
                try self.tone(path, tone, 3)
                var chunk = self.chunk(path, file, from: 0, to: 0)
                chunk.presentationStart = host(end)
                let spans = (0..<100).map { index in
                    let start = end
                    end += 30_000_000 + drift
                    return MeetingAudioClockSpan(frameStart: Double(index * 480), frameEnd: Double((index + 1) * 480), hostStart: host(start), hostEnd: host(end))
                }
                chunk.presentationEnd = host(end)
                chunk.captureAnalysisAsset = .init(role: .captureAnalysis, encoding: .linearPCMFloat32CAFV1, presence: .ready, relativeFilePath: path,
                                                   byteCount: 128, sha256: "synthetic", sampleRate: 16_000, channelCount: 1, frameCount: 48_000)
                chunk.clockMapping = .init(frameCount: 48_000, spans: spans)
                return chunk
            }
        }
        for drift in [Int64(0), 30_000, -30_000] {
            try? FileManager.default.removeItem(at: self.folder)
            try FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
            var session = self.session([self.track(.microphone, try measured("mic", tone: 440, drift: drift)), self.track(.applicationAudio, try measured("call", tone: 880, drift: 0))])
            session.timebase.recordingTimePolicy = .hostMonotonicV1
            session.timebase.startedHostTime = 10_000_000_000

            let sound = try await MeetingSegmentPlayback.wholeRecording(of: session, directory: self.folder), played = try self.heard(sound)

            let microphone = 6 + Double(drift) * 200 / 1e9
            XCTAssertEqual(sound.stretches.count, 1)
            XCTAssertEqual(sound.end, max(6, microphone), accuracy: 0.001)
            XCTAssertEqual(Double(played.count) / 16_000, max(6, microphone), accuracy: 0.002)
            for (frequency, end) in [(440.0, microphone), (880, 6)] {
                let quiet = stride(from: 0.025, to: end - 0.05, by: 0.025).filter { self.level(frequency, in: played, from: $0, to: $0 + 0.025) < 0.12 }
                XCTAssertEqual(quiet, [], "\(frequency) is missing at these seconds, drift \(drift)")
            }
        }
    }

    /// One voice whose sound is lost does not take the other one with it.
    func testALostVoiceLeavesTheOtherOne() async throws {
        try self.tone("call.caf", 660, 2)
        let microphone = self.track(.microphone, [self.chunk("gone.caf", from: 0, to: 3)]), call = self.track(.applicationAudio, [self.chunk("call.caf", from: 1, to: 3)])
        let session = self.session([microphone, call])
        let sound = try await MeetingSegmentPlayback.wholeRecording(of: session, directory: self.folder)
        XCTAssertEqual(Array(sound.tracks.keys), [call.id])
        XCTAssertEqual(sound.stretches.map(\.position), [1])
        XCTAssertEqual(self.level(660, in: try self.heard(sound), from: 0.1, to: 1.9), 0.3, accuracy: 0.02, "Alone it is as loud as it was")

        try FileManager.default.removeItem(at: self.folder.appendingPathComponent("call.caf"))
        do {
            _ = try await MeetingSegmentPlayback.wholeRecording(of: session, directory: self.folder)
            XCTFail("Nothing is left to hear")
        } catch {}
    }

    func testTheSoundIsAdmittedAsForTheSharedFile() async throws {
        try self.tone("mic.caf", 440, 1)
        let microphone = self.track(.microphone, [self.chunk("mic.caf", from: 0, to: 1)])
        let session = self.session([microphone])
        let sound = try await MeetingSegmentPlayback.wholeRecording(of: session, directory: self.folder)
        XCTAssertEqual(Array(sound.tracks.keys), [microphone.id])
        XCTAssertNil(sound.mix, "One track plays as it did")
        XCTAssertTrue(Plan.hasWholeRecording(session, with: microphone.id))
        XCTAssertFalse(Plan.hasWholeRecording(session, with: UUID()))
        var deleted = session, unfinished = session, drifting = session
        deleted.retention.audioDeletedAt = Date()
        unfinished.audioTracks[0].chunks[0].byteCount = 0
        drifting.audioTracks[0].clockDrift = .init(cumulativeAbsorbedSeconds: 0.2, elapsedValidHostSeconds: 100, eligible: true)
        for refused in [deleted, unfinished] {
            XCTAssertFalse(Plan.hasWholeRecording(refused, with: microphone.id))
            do {
                _ = try await MeetingSegmentPlayback.wholeRecording(of: refused, directory: self.folder)
                XCTFail("It must not be heard")
            } catch {}
        }
        XCTAssertFalse(Plan.hasWholeRecording(drifting, with: microphone.id), "Its words would be at other times")
    }

    // MARK: - The player

    static let ada = "Let us start with queue books today please", grace = "Agreed tomorrow", end = "See you then"

    /// Ada speaks into the microphone, a word a second. Grace is heard in the call, first while Ada speaks and then alone.
    static func recording(in store: any MeetingSessionStoring, voices: Int = 2) async throws -> MeetingSession {
        var session = MeetingSession(configuration: .init(
            mode: voices == 1 ? .inRoom : .systemAudio, title: "Synthetic call", microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"),
            audioStorageMode: .retainedFiles), timebase: PichiMeetingUIFixtures.timebase)
        session.profileOwnership = .guest
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        for kind in [MeetingAudioTrackKind.microphone, .applicationAudio].prefix(voices) {
            let writer = try MeetingAudioChunkWriter(
                track: .init(id: UUID(), kind: kind, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic", format: nil,
                             timebase: PichiMeetingUIFixtures.timebase, health: .waiting, chunks: []),
                sessionDirectory: directory, chunkDuration: 60, eventHandler: { _ in })
            for second in 0..<13 {
                let sound = try MeetingCapturePCMConverter.sampleBuffer(
                    buffer: PichiMeetingUIFixtures.quietBuffer(seconds: 1), presentationTime: CMTime(value: CMTimeValue(second), timescale: 1))
                while !writer.enqueue(sound) { try await Task.sleep(for: .milliseconds(5)) }
            }
            await session.audioTracks.append(writer.stop())
        }
        session.state = .completed
        session.endedAt = session.startedAt.addingTimeInterval(13)
        session = PichiMeetingUIFixtures.withTranscript(session, texts: [Self.ada, Self.grace, Self.end])
        session.transcriptSegments[2].speakerID = session.speakers[1].id
        for (index, (start, end)) in [(0.0, 8.0), (3.2, 4.4), (9, 12)].enumerated() {
            session.transcriptSegments[index].start = .init(value: Int64(start * 1000), timescale: 1000)
            session.transcriptSegments[index].end = .init(value: Int64(end * 1000), timescale: 1000)
            session.transcriptSegments[index].nativeTiming = .init(start: start, end: end)
            session.transcriptSegments[index].sourceTrackID = session.audioTracks[index == 0 ? 0 : voices - 1].id
        }
        session = PichiMeetingUIFixtures.wordByWord(session)
        try await store.save(session)
        return session
    }

    private func paragraphs(of session: MeetingSession) -> [MeetingTranscriptExporter.DisplayParagraph] {
        [0..<8, 8..<10, 10..<13].map { .init(segments: Array(session.transcriptSegments[$0])) }
    }

    private func wait(_ what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out: \(what)", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func player(of playback: MeetingSegmentPlayback) -> AVPlayer? {
        Mirror(reflecting: playback).children.first { $0.label == "player" }?.value as? AVPlayer
    }

    func testAWordOfTheOtherVoiceNeedsNoLoading() async throws {
        let store = MeetingSessionStore(rootDirectory: self.folder), session = try await Self.recording(in: store)
        let paragraphs = self.paragraphs(of: session), ids = paragraphs.map(\.id), tracks = session.audioTracks.map(\.id)
        let places = MeetingSpokenWords.places(of: paragraphs, withEnds: true)
        let playback = MeetingSegmentPlayback(store: store)
        defer { playback.stop() }
        playback.play(session: session, trackID: tracks[0], places: places, from: .init(position: 2), in: ids[0])
        XCTAssertTrue(playback.isWholeRecording)
        try await self.wait("the sound") { playback.progress.isPlaying }
        XCTAssertEqual(playback.progress.duration, 13, accuracy: 0.05)
        let player = try XCTUnwrap(self.player(of: playback)), item = try XCTUnwrap(player.currentItem)
        XCTAssertEqual(item.asset.tracks(withMediaType: .audio).count, 2)
        XCTAssertEqual(item.audioMix?.inputParameters.count, 2)
        try await self.wait("the other voice to fall in") { (playback.position ?? 0) > 3.3 }
        XCTAssertEqual(playback.activeSegmentID, ids[0], "The page stays with Ada")

        playback.play(session: session, trackID: tracks[1], places: places, from: .init(position: 3.8), in: ids[1], isApproximate: true)
        XCTAssertFalse(playback.isLoading)
        XCTAssertTrue(self.player(of: playback)?.currentItem === item)
        XCTAssertEqual(playback.activeSegmentID, ids[1], "The clicked paragraph, although Ada speaks as well")
        XCTAssertTrue(playback.isApproximate)
        try await self.wait("Ada again") { playback.activeSegmentID == ids[0] }
        XCTAssertFalse(playback.isApproximate, "Her words are where they are said")
        XCTAssertGreaterThan(playback.position ?? 0, 4.3)

        playback.togglePause()
        playback.seek(to: 10)
        XCTAssertEqual(playback.activeSegmentID, ids[2])
        playback.show(places: [.init(segmentID: ids[1], start: 0)], of: session.id)
        XCTAssertEqual(playback.activeSegmentID, ids[1], "A new grouping takes effect even at the same paused moment")
        playback.show(places: places, of: session.id)
        XCTAssertEqual(playback.activeSegmentID, ids[2])
        var corrected = session
        corrected.transcriptSegments[4].text = "QuickBooks"
        playback.stopIfReplaced(in: corrected)
        XCTAssertNotNil(playback.activeSegmentID, "Corrected words keep their sound")
        corrected.transcriptSegments.removeLast(3)
        playback.stopIfReplaced(in: corrected)
        XCTAssertNil(playback.activeSegmentID, "Another transcript has other words")
        XCTAssertNil(playback.position)
    }

    /// The silence before a word is one in its own track. Somebody else may speak through it.
    func testTheSoundOfAWordIsLookedForInItsOwnVoice() async throws {
        try self.tone("mic.caf", 440, 6)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
        buffer.frameLength = 96_000
        for frame in 0..<96_000 {
            buffer.floatChannelData?[0][frame] = (frame < 24_000 || frame >= 64_000 ? 0.2 : 0.0002) * sin(Float(frame) * 0.2)
        }
        do { try AVAudioFile(forWriting: self.folder.appendingPathComponent("call.caf"), settings: format.settings).write(from: buffer) }
        let microphone = self.track(.microphone, [self.chunk("mic.caf", from: 0, to: 6)]), call = self.track(.applicationAudio, [self.chunk("call.caf", from: 0, to: 6)])
        let sound = try await MeetingSegmentPlayback.wholeRecording(of: self.session([microphone, call]), directory: self.folder)
        let own = await MeetingSoundStart.find(in: sound.composition, track: sound.tracks[call.id], from: 3, to: 5)
        XCTAssertEqual(own, 3.95, accuracy: 0.03)
        let other = await MeetingSoundStart.find(in: sound.composition, track: sound.tracks[microphone.id], from: 3, to: 5)
        XCTAssertEqual(other, 3)
    }
}
