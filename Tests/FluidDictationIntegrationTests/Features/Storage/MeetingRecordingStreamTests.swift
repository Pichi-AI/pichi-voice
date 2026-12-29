import AVFoundation
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// The one compressed file of a recording: a click at every full second of the meeting's clock must be found at
/// that second again, by our reader and by the system's, whatever happened to the writer.
final class MeetingRecordingStreamTests: XCTestCase {
    private typealias Stream = MeetingRecordingStream
    private let microphone = MeetingRecordingStream.Source.microphone
    private let application = MeetingRecordingStream.Source.applicationAudio

    func testTwoSourcesWithAGapKeepTheirPlacesInOneOrdinaryFile() async throws {
        let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = Stream.url(in: directory), stream = try XCTUnwrap(Stream.attach(sessionDirectory: directory)), other = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
        XCTAssertTrue(stream === other, "Both sources of a call write one file")
        // The microphone began half a second before the call and was away for ten seconds.
        try self.feed(stream, self.application, 20..<100, channels: 2)
        try self.feed(stream, self.microphone, 15..<100)
        let range = try self.feed(stream, self.microphone, 200..<260)
        try self.feed(stream, self.application, 100..<260, channels: 2)
        try stream.finish(source: self.microphone)
        let before = try MeetingRecordingLibrary.extent(of: url, track: 2, frames: range)
        try stream.detach()
        XCTAssertTrue(Stream.isOpen(in: directory), "The file is finished by the last source")
        try other.detach()
        XCTAssertFalse(Stream.isOpen(in: directory))

        XCTAssertEqual(try MeetingRecordingLibrary.extent(of: url, track: 2, frames: range), before, "The index changes no sound")
        XCTAssertTrue(try self.contents(url).isFinished)
        XCTAssertEqual(try self.clicks(url, self.application, origin: 2), Array(2..<26))
        XCTAssertEqual(try self.clicks(url, self.microphone, origin: 2), Array(2..<10) + Array(20..<26))
        // Any player sees two tracks that begin together, at the first sound of the recording.
        let start = try self.contents(url).playbackStart
        XCTAssertEqual(start, -0.5, accuracy: 0.001)
        let system = try await self.systemClicks(url, origin: 2 + start)
        XCTAssertEqual(system, [1: Array(2..<26), 2: Array(2..<10) + Array(20..<26)])
    }

    func testFirstSaveAcceptsAnEarlierMicrophoneTrackInTheSharedFile() async throws {
        let root = try self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingSessionStore(rootDirectory: root)
        let timebase = MeetingTimebaseMetadata(
            startedHostTime: 0,
            machTimebaseNumerator: 1,
            machTimebaseDenominator: 1,
            firstPresentationTime: nil
        )
        var meeting = MeetingSession(
            configuration: .init(
                mode: .onlineCall,
                title: "Test",
                applicationAudioScope: .systemAudio,
                microphone: .init(captureDeviceID: "test", displayName: "Test"),
                audioStorageMode: .retainedFiles
            ),
            timebase: timebase
        )
        let directory = try await store.sessionDirectory(for: meeting.id)
        let stream = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
        let call = try self.feed(stream, self.application, 10..<40, channels: 2)
        let early = try self.feed(stream, self.microphone, 5..<40)
        XCTAssertEqual(early.lowerBound, -24_000)
        try stream.detach()
        for (kind, frames) in [(MeetingAudioTrackKind.applicationAudio, call), (.microphone, early)] {
            let source = Stream.Source(kind)
            let extent = try MeetingRecordingLibrary.extent(of: Stream.url(in: directory), track: source.number, frames: frames)
            let path = MeetingRecordingStreamSink.relativePath
            let audio = MeetingAudioAsset(
                role: .captureAnalysis,
                encoding: .aacLCRecordingV1,
                presence: .ready,
                relativeFilePath: path,
                byteCount: extent.byteCount,
                sha256: extent.sha256,
                sampleRate: extent.sampleRate,
                channelCount: extent.channelCount,
                frameCount: Int64(frames.count),
                recordingTrack: source.number,
                startFrame: frames.lowerBound
            )
            var chunk = MeetingAudioChunk(
                id: UUID(),
                sequence: 0,
                relativeFilePath: path,
                presentationStart: .init(value: 48_000 + frames.lowerBound, timescale: 48_000),
                presentationEnd: .init(value: 48_000 + frames.upperBound, timescale: 48_000),
                discontinuities: [],
                sha256: extent.sha256,
                byteCount: extent.byteCount,
                finalizationState: .finalized
            )
            chunk.captureAnalysisAsset = audio
            meeting.audioTracks.append(.init(
                id: UUID(),
                kind: kind,
                sourceIdentifier: source.name,
                sourceDisplayName: source.name,
                format: nil,
                timebase: timebase,
                health: .waiting,
                chunks: [chunk]
            ))
        }
        meeting.endedAt = meeting.startedAt.addingTimeInterval(4)
        meeting.state = .completed
        for invalidStart in [Int64.min, Int64.max] {
            var invalid = meeting
            invalid.audioTracks[1].chunks[0].captureAnalysisAsset?.startFrame = invalidStart
            do {
                try await store.save(invalid)
                XCTFail("A range outside the microphone track cannot establish a first recording")
            } catch MeetingSessionStoreError.sessionDeleted {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("session.json").path))
        }
        try await store.save(meeting)
        let reopened = try await MeetingSessionStore(rootDirectory: root).loadTranscript(id: meeting.id)
        XCTAssertEqual(reopened?.audioTracks, meeting.audioTracks)
    }

    func testExtentChecksTheLeadInAndLastFrameBeforePacketArithmetic() throws {
        let directory = try self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stream = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
        try self.feed(stream, self.microphone, 0..<10)
        try stream.detach()
        let url = Stream.url(in: directory)
        let contents = try self.contents(url)
        let number = self.microphone.number
        let track = try XCTUnwrap(contents.tracks.first { $0.number == number })
        let first = -track.leadIn, end = contents.lastFrame(of: number)
        XCTAssertLessThan(first, 0)
        XCTAssertNoThrow(try MeetingRecordingLibrary.extent(of: url, track: number, frames: first..<end))
        for frames in [(first - 1)..<end, Int64.min..<Int64.min] {
            XCTAssertThrowsError(try MeetingRecordingLibrary.extent(of: url, track: number, frames: frames)) {
                XCTAssertEqual($0 as? MeetingRecordingContainer.Failure, .damaged)
            }
        }
        for frames in [first..<(end + 1), (Int64.max - 1)..<Int64.max] {
            XCTAssertThrowsError(try MeetingRecordingLibrary.extent(of: url, track: number, frames: frames)) {
                XCTAssertEqual($0 as? MeetingRecordingContainer.Failure, .notYetWritten)
            }
        }
    }

    func testAKilledRecordingLosesAtMostItsLastSeconds() async throws {
        let running = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: running) }
        let stream = try XCTUnwrap(Stream.attach(sessionDirectory: running))
        try self.feed(stream, self.application, 0..<1, channels: 2)
        try stream.mark(JSONEncoder().encode(MeetingRecordingPart(track: 1, firstFrame: 0, origin: 0)))
        for second in 0..<20 {
            try self.feed(stream, self.application, max(1, second * 10)..<(second * 10 + 10), channels: 2, startsPart: false)
            try self.feed(stream, self.microphone, (second * 10)..<(second * 10 + 10), startsPart: second == 0)
        }
        let whole = try Data(contentsOf: Stream.url(in: running))
        // The power can also leave a torn end, or one that the disk never filled.
        let tails: [(cut: Int, zeros: Int)] = [(0, 0), (1, 0), (300, 0), (2000, 0), (1, 1), (300, 300), (2000, 2000), (0, 5000)]
        for tail in tails {
            let left = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: left) }
            let url = Stream.url(in: left)
            try (whole.dropLast(tail.cut) + Data(count: tail.zeros)).write(to: url)
            try Stream.recover(sessionDirectory: left)
            let recovered = try Data(contentsOf: url)
            XCTAssertTrue(try self.contents(url).isFinished, "\(tail)")
            for source in [self.application, self.microphone] {
                let found = try self.clicks(url, source, origin: 0)
                XCTAssertEqual(found, Array(0..<found.count), "\(tail) \(source.name)")
                XCTAssertGreaterThanOrEqual(found.count, 18, "\(tail) \(source.name)")
            }
            let system = try await self.systemClicks(url, origin: 0)
            XCTAssertGreaterThanOrEqual(system[1]?.count ?? 0, 18, "\(tail)")
            try Stream.recover(sessionDirectory: left)
            XCTAssertEqual(try Data(contentsOf: url), recovered, "A second recovery changes nothing")
        }
        try stream.detach()
    }

    /// A damaged fragment inside a call is not a torn end. Neither repair nor resuming can consume what follows.
    func testDamageInsideARecordingLeavesBothSourcesIntactForRecovery() throws {
        let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = Stream.url(in: directory)
        let running = Stream(url: url)
        try self.feed(running, self.microphone, 0..<10)
        try running.mark(JSONEncoder().encode(MeetingRecordingPart(track: 2, firstFrame: 0, origin: 0)))
        try self.feed(running, self.microphone, 10..<45, startsPart: false)
        try self.feed(running, self.application, 0..<50, channels: 2)
        try self.feed(running, self.microphone, 45..<80, startsPart: false)
        let contents = try self.contents(url), whole = try Data(contentsOf: url)
        let firstCall = try XCTUnwrap(contents.runs[1]?.first)
        let lastMic = try XCTUnwrap(contents.runs[2]?.last)
        XCTAssertLessThan(firstCall.offset, lastMic.offset)
        let payload = Int(firstCall.offset)
        let header = try XCTUnwrap(whole.range(of: Data("moof".utf8), options: .backwards, in: 0..<payload))
        func expectPreserved(_ damaged: Data, line: UInt = #line) throws {
            let left = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: left) }
            let target = Stream.url(in: left)
            try damaged.write(to: target)
            XCTAssertThrowsError(try Stream.recover(sessionDirectory: left)) {
                XCTAssertEqual($0 as? MeetingRecordingContainer.Failure, .damaged)
            }
            XCTAssertEqual(try Data(contentsOf: target), damaged, "Recovery changed the original", line: line)
            let next = try XCTUnwrap(Stream.attach(sessionDirectory: left))
            XCTAssertThrowsError(try self.feed(next, self.microphone, 90..<100)) {
                XCTAssertEqual($0 as? MeetingRecordingContainer.Failure, .damaged)
            }
            try next.detach()
            XCTAssertEqual(try Data(contentsOf: target), damaged, "Continuation changed the original", line: line)
        }
        for byte in [payload, payload - 4, payload - 8, header.lowerBound, header.lowerBound - 4] {
            var damaged = whole
            damaged[byte] ^= 0xff
            try expectPreserved(damaged)
        }
        var falseIndex = whole
        falseIndex.replaceSubrange(header, with: "moov".utf8)
        try expectPreserved(falseIndex)
        let indexOffset = header.lowerBound - 4
        let tailSize = UInt32(whole.count - indexOffset).bigEndian
        falseIndex.replaceSubrange(indexOffset..<header.lowerBound, with: withUnsafeBytes(of: tailSize) { Data($0) })
        try expectPreserved(falseIndex)

        let lastOffset = Int(lastMic.offset)
        var oversized = whole
        let beyondEOF = UInt32(whole.count - lastOffset + 9).bigEndian
        oversized.replaceSubrange((lastOffset - 8)..<(lastOffset - 4), with: withUnsafeBytes(of: beyondEOF) { Data($0) })
        try expectPreserved(oversized)

        // A damaged mark claims the rest of the file. The next moof straddles two 64 KiB reads.
        let start = header.lowerBound - 4
        var mark = Data([0, 2, 0, 0]) + Data("uuid".utf8)
        mark.append(Data(count: (1 << 16) - 6))
        try expectPreserved(whole.prefix(start) + mark + whole.suffix(from: start))
        try expectPreserved(whole.prefix(start) + Data(count: 32) + whole.suffix(from: start))
    }

    func testARefusingDiskIsCaughtUpWithoutLosingSound() throws {
        let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let isFull = Flag(), url = Stream.url(in: directory)
        let stream = Stream(url: url, writeHook: { _ in isFull.value ? ENOSPC : nil })
        try self.feed(stream, self.microphone, 0..<50)
        isFull.value = true
        let refused = try self.feed(stream, self.microphone, 50..<350, startsPart: false)
        XCTAssertThrowsError(try MeetingRecordingLibrary.extent(of: url, track: 2, frames: refused)) {
            XCTAssertEqual($0 as? MeetingRecordingContainer.Failure, .notYetWritten, "Sound that is not on the disk is never called saved")
        }
        isFull.value = false
        try self.feed(stream, self.microphone, 350..<400, startsPart: false)
        try stream.finish(source: self.microphone)
        XCTAssertNoThrow(try MeetingRecordingLibrary.extent(of: url, track: 2, frames: refused, syncing: true))
        XCTAssertEqual(try self.clicks(url, self.microphone, origin: 0), Array(0..<40))
    }

    /// The disk is still full when the recording ends. The writer has to say so, and takes nothing for saved.
    func testAnEndThatTheDiskRefusesIsAnError() throws {
        let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let isFull = Flag(), url = Stream.url(in: directory)
        let stream = try XCTUnwrap(Stream.attach(sessionDirectory: directory, writeHook: { _ in isFull.value ? ENOSPC : nil }))
        try self.feed(stream, self.microphone, 0..<50)
        try stream.mark(JSONEncoder().encode(MeetingRecordingPart(track: 2, firstFrame: 0, origin: 0)))
        XCTAssertFalse(stream.isBehind)
        isFull.value = true
        try self.feed(stream, self.microphone, 50..<100, startsPart: false)
        XCTAssertTrue(stream.isBehind)
        XCTAssertThrowsError(try stream.finish(source: self.microphone))
        XCTAssertThrowsError(try stream.detach())
        XCTAssertFalse(Stream.isOpen(in: directory))
        isFull.value = false
        try Stream.recover(sessionDirectory: directory)
        XCTAssertTrue(try self.contents(url).isFinished)
        XCTAssertEqual(try self.clicks(url, self.microphone, origin: 0), Array(0..<5))
    }

    /// The power goes while a finished file is opened again: its header still says that it is finished, and the index is gone.
    func testAFinishedHeaderWithoutAnIndexIsRepaired() async throws {
        let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = Stream.url(in: directory), stream = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
        try self.feed(stream, self.microphone, 0..<50)
        try stream.mark(JSONEncoder().encode(MeetingRecordingPart(track: 2, firstFrame: 0, origin: 0)))
        try stream.detach()
        let whole = try self.contents(url)
        XCTAssertTrue(whole.isFinished)
        for left in [whole.end, whole.end + 40] {
            XCTAssertEqual(truncate(url.path, off_t(left)), 0)
            XCTAssertFalse(try self.contents(url).isFinished)
            try Stream.recover(sessionDirectory: directory)
            XCTAssertTrue(try self.contents(url).isFinished)
            let system = try await self.systemClicks(url, origin: 0)
            XCTAssertEqual(system, [2: Array(0..<5)])
        }
    }

    /// Somebody read a killed recording before it was recovered. What was cut off its end is not believed afterwards.
    func testNothingIsBelievedOfAnEndThatRecoveryCutOff() throws {
        let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        for goesOn in [false, true] {
            let folder = directory.appendingPathComponent(goesOn ? "on" : "end", isDirectory: true)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("tracks"), withIntermediateDirectories: true)
            let url = Stream.url(in: folder), stream = Stream(url: url)
            // The index of a minute is longer than the second that is cut off, so the file ends behind its old end again.
            try self.feed(stream, self.microphone, 0..<20)
            try stream.mark(JSONEncoder().encode(MeetingRecordingPart(track: 2, firstFrame: 0, origin: 0)))
            try self.feed(stream, self.microphone, 20..<600, startsPart: false)
            let read = try self.contents(url), last = try XCTUnwrap(read.runs[2]?.last)
            // The disk knew the length of the last piece and never got its sound.
            let damaged = try FileHandle(forWritingTo: url)
            try damaged.seek(toOffset: UInt64(last.offset)); try damaged.write(contentsOf: Data(count: 64)); try damaged.close()
            XCTAssertEqual(try self.contents(url).packetCount(of: 2), read.packetCount(of: 2))
            if goesOn {
                let next = try XCTUnwrap(Stream.attach(sessionDirectory: folder))
                try self.feed(next, self.microphone, 700..<900)
                XCTAssertGreaterThan(try self.contents(url).packetCount(of: 2), read.packetCount(of: 2), "A reader follows the file while it grows")
                try next.detach()
            } else {
                try Stream.recover(sessionDirectory: folder)
            }
            let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64), now = try self.contents(url)
            XCTAssertGreaterThan(size, read.end)
            XCTAssertTrue(now.isFinished)
            if !goesOn { XCTAssertEqual(now.packetCount(of: 2), last.firstPacket) }
            var fresh = MeetingRecordingContents()
            let file = open(url.path, O_RDONLY); defer { close(file) }
            try fresh.read(file, checking: true)
            XCTAssertEqual(now.packetCount(of: 2), fresh.packetCount(of: 2))
            XCTAssertEqual(now.end, fresh.end)
        }
    }

    /// One source began before the one that opened the file. A player still shows its beginning after the file went on.
    func testAFileThatGoesOnKeepsTheSoundBeforeItsFirstFrame() throws {
        let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = Stream.url(in: directory), first = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
        try self.feed(first, self.application, 10..<40, channels: 2)
        try first.mark(JSONEncoder().encode(MeetingRecordingPart(track: 1, firstFrame: 0, origin: 1)))
        let early = try self.feed(first, self.microphone, 5..<40)
        XCTAssertEqual(early.lowerBound, -24_000)
        try first.mark(JSONEncoder().encode(MeetingRecordingPart(track: 2, firstFrame: early.lowerBound, origin: 1)))
        try first.detach()
        XCTAssertEqual(try self.contents(url).playbackStart, -0.5, accuracy: 0.001)
        let second = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
        try self.feed(second, self.microphone, 60..<80)
        try second.detach()
        XCTAssertEqual(try self.contents(url).playbackStart, -0.5, accuracy: 0.001)
    }

    /// The other source keeps the file open while the microphone stops and comes back.
    func testReturningSourceExcludesEncoderPaddingFromItsSoundAndGap() async throws {
        for start in [1, 3] {
            let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
            let url = Stream.url(in: directory)
            let call = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
            let first = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
            try self.feed(call, self.application, 0..<40, channels: 2)
            try self.feed(first, self.microphone, 0..<10)
            try first.finish(source: self.microphone)
            try first.detach()
            let second = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
            let range = try self.feed(second, self.microphone, (start * 10)..<((start + 1) * 10))
            try second.finish(source: self.microphone)
            try second.detach()
            try call.detach()

            XCTAssertEqual(range.count, 48_000, "Only the captured second belongs to this part")
            let reader = try MeetingRecordingReader(url: url, track: 2, frames: range)
            XCTAssertEqual(try self.clicks(reader, from: Double(start)), [start])
            if start == 3 {
                XCTAssertEqual(range.lowerBound, 144_000, "Encoder padding consumes part of the pause")
                let system = try await self.systemClicks(url, origin: 0)
                XCTAssertEqual(system, [1: [0, 1, 2, 3], 2: [0, 3]])
            }
        }
    }

    func testAFinishedFileGoesOnWithItsClock() async throws {
        let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = Stream.url(in: directory)
        let first = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
        try self.feed(first, self.microphone, 30..<60)
        try first.mark(JSONEncoder().encode(MeetingRecordingPart(track: 2, firstFrame: 0, origin: 3)))
        try first.detach()
        let second = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
        try self.feed(second, self.microphone, 100..<130)
        XCTAssertEqual(second.originSecond, 3)
        XCTAssertFalse(try self.contents(url).isFinished)
        try second.detach()
        XCTAssertTrue(try self.contents(url).isFinished)
        XCTAssertEqual(try self.clicks(url, self.microphone, origin: 3), Array(3..<6) + Array(10..<13))
        let system = try await self.systemClicks(url, origin: 3)
        XCTAssertEqual(system, [2: Array(3..<6) + Array(10..<13)])
    }

    /// The file promises both voices from its beginning and only learns the format of the second one when it is heard.
    /// Somebody who has read the file before must not go on with the old promise.
    func testAReaderLearnsTheFormatOfAVoiceThatBeginsLater() async throws {
        let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = Stream.url(in: directory), stream = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
        try self.feed(stream, self.microphone, 0..<50)
        try stream.mark(JSONEncoder().encode(MeetingRecordingPart(track: 2, firstFrame: 0, origin: 0)))
        let promised = try XCTUnwrap(self.contents(url).tracks.first { $0.number == 1 })
        XCTAssertEqual(promised.sampleRate, 48_000)
        XCTAssertEqual(promised.channelCount, 2)

        try self.feed(stream, self.application, 50..<100, rate: 24_000, channels: 1)
        let heard = try XCTUnwrap(self.contents(url).tracks.first { $0.number == 1 })
        XCTAssertEqual(heard.sampleRate, 24_000)
        XCTAssertEqual(heard.channelCount, 1)
        try stream.detach()

        XCTAssertEqual(try self.clicks(url, self.application, origin: 0), Array(5..<10))
        XCTAssertEqual(try self.clicks(url, self.microphone, origin: 0), Array(0..<5))
        let system = try await self.systemClicks(url, origin: 0)
        XCTAssertEqual(system, [1: Array(5..<10), 2: Array(0..<5)])

        // The recording goes on, and its new index is noticed as well.
        XCTAssertEqual(try self.contents(url).playbackStart, 0, accuracy: 0.001)
        let again = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
        try self.feed(again, self.application, 120..<150, rate: 24_000, channels: 1)
        try again.detach()
        XCTAssertTrue(try self.contents(url).isFinished)
        XCTAssertEqual(try self.clicks(url, self.application, origin: 0), Array(5..<10) + Array(12..<15))
    }

    func testAnotherSampleRateIsConvertedAndStaysInPlace() throws {
        let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let stream = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
        try self.feed(stream, self.microphone, 0..<50)
        try self.feed(stream, self.microphone, 50..<100, rate: 24_000, channels: 2)
        XCTAssertGreaterThan(try stream.endPart(source: self.microphone), 0, "A conversion gives back its last frames at the end of a part")
        try self.feed(stream, self.microphone, 100..<150)
        try stream.detach()
        XCTAssertEqual(try self.contents(Stream.url(in: directory)).tracks.first { $0.number == 2 }?.sampleRate, 48_000)
        XCTAssertEqual(try self.clicks(Stream.url(in: directory), self.microphone, origin: 0), Array(0..<15))
    }

    func testHoursOfAbsenceCostAlmostNothing() throws {
        let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = Stream.url(in: directory), stream = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
        try self.feed(stream, self.microphone, 0..<10)
        let range = try self.feed(stream, self.microphone, 36_000..<36_020)
        try stream.detach()
        XCTAssertEqual(range.lowerBound, 3600 * 48_000, "The part lies at its hour")
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        XCTAssertLessThan(size, 3_000_000)
        let reader = try MeetingRecordingReader(url: url, track: 2, frames: range)
        XCTAssertEqual(try self.clicks(reader, from: 3600), [3600, 3601])
    }

    /// A source comes back after most of a day while the disk refuses everything: the silence of its absence does not
    /// fill the memory, and once the disk takes sound again the part still lies at its hour.
    func testALongAbsenceDoesNotFillTheMemoryOfARefusingDisk() throws {
        let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let isFull = Flag(), url = Stream.url(in: directory)
        let stream = try XCTUnwrap(Stream.attach(sessionDirectory: directory, writeHook: { _ in isFull.value ? ENOSPC : nil }))
        try self.feed(stream, self.microphone, 0..<10)
        isFull.value = true
        for _ in 0..<3 { XCTAssertThrowsError(try self.feed(stream, self.microphone, 720_000..<720_010)) }
        XCTAssertGreaterThan(stream.waitingBytes, 0)
        XCTAssertLessThan(stream.waitingBytes, Stream.maximumUnwrittenBytes * 5 / 4)
        isFull.value = false
        let range = try self.feed(stream, self.microphone, 720_010..<720_030)
        try stream.detach()
        XCTAssertEqual(range.lowerBound, 72_001 * 48_000)
        let reader = try MeetingRecordingReader(url: url, track: 2, frames: range)
        XCTAssertEqual(try self.clicks(reader, from: 72_001), [72_001, 72_002])
    }

    func testARecordingOfAPhoneKeepsItsRate() throws {
        let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = Stream.url(in: directory), stream = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
        try self.feed(stream, self.microphone, 0..<100, rate: 16_000)
        try stream.detach()
        let track = try XCTUnwrap(self.contents(url).tracks.first { $0.number == 2 })
        XCTAssertEqual(track.sampleRate, 16_000)
        XCTAssertEqual(track.channelCount, 1)
        XCTAssertEqual(try self.clicks(url, self.microphone, origin: 0), Array(0..<10))
    }

    func testTwoSourcesOnTwoThreadsAndAReaderAtTheSameTime() async throws {
        let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = Stream.url(in: directory), stream = try XCTUnwrap(Stream.attach(sessionDirectory: directory))
        try self.feed(stream, self.application, 0..<10, channels: 2)
        let microphone = self.microphone, application = self.application
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try self.feed(stream, microphone, 0..<600) }
            group.addTask { try self.feed(stream, application, 10..<600, channels: 2, startsPart: false) }
            group.addTask {
                for _ in 0..<40 {
                    let found = try self.contents(url)
                    for track in found.tracks where found.lastFrame(of: track.number) > 0 {
                        _ = try MeetingRecordingLibrary.extent(of: url, track: track.number, frames: 0..<found.lastFrame(of: track.number))
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            try await group.waitForAll()
        }
        try stream.detach()
        XCTAssertEqual(try self.clicks(url, microphone, origin: 0), Array(0..<60))
        XCTAssertEqual(try self.clicks(url, application, origin: 0), Array(0..<60))
    }

    func testAForeignFileIsNeitherReadNorChanged() throws {
        let directory = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = Stream.url(in: directory), foreign = Data("not a recording, but somebody's file of some length".utf8)
        try foreign.write(to: url)
        XCTAssertNil(Stream.attach(sessionDirectory: directory))
        XCTAssertThrowsError(try Stream.recover(sessionDirectory: directory))
        XCTAssertThrowsError(try MeetingRecordingReader(url: url, track: 2))
        XCTAssertEqual(try Data(contentsOf: url), foreign)
    }

    // MARK: Clicks

    /// Tenths of a second of the meeting's clock, with a short tone at every full second.
    @discardableResult
    private nonisolated func feed(_ stream: Stream, _ source: Stream.Source, _ tenths: Range<Int>, rate: Double = 48_000,
                                  channels: Int = 1, startsPart: Bool = true) throws -> Range<Int64> {
        let frames = Int(rate / 10)
        var first: Int64?, end: Int64 = 0
        for tenth in tenths {
            var samples = [Float](repeating: 0, count: frames * channels)
            if tenth.isMultiple(of: 10) {
                for frame in 0..<(frames / 5) {
                    let value = 0.8 * Float(sin(2 * .pi * 1000 * Double(frame) / rate))
                    for channel in 0..<channels { samples[frame * channels + channel] = value }
                }
            }
            let added = try stream.append(samples.withUnsafeBytes { Data($0) }, sampleRate: rate, channelCount: channels, source: source,
                                          startingPartAt: startsPart && tenth == tenths.lowerBound ? Double(tenth) / 10 : nil)
            first = first ?? added.firstFrame; end = added.firstFrame + added.frameCount
        }
        return (first ?? 0)..<end
    }

    private nonisolated func contents(_ url: URL) throws -> MeetingRecordingContents {
        let (file, contents) = try MeetingRecordingLibrary.open(url)
        close(file)
        return contents
    }

    /// The full seconds at which our reader hears a click; one that lies elsewhere fails.
    private func clicks(_ url: URL, _ source: Stream.Source, origin: Double, file: StaticString = #filePath, line: UInt = #line) throws -> [Int] {
        let contents = try self.contents(url), track = try XCTUnwrap(contents.tracks.first { $0.number == source.number })
        let start = -Int64(track.sampleRate * 0.6)
        let reader = try MeetingRecordingReader(url: url, track: source.number, frames: start..<contents.lastFrame(of: source.number))
        return try self.clicks(reader, from: origin - 0.6, file: file, line: line)
    }

    private func clicks(_ reader: MeetingRecordingReader, from second: Double, file: StaticString = #filePath, line: UInt = #line) throws -> [Int] {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: 5000))
        var found = Clicks(rate: reader.processingFormat.sampleRate, start: second)
        while reader.framePosition < reader.length {
            try reader.read(into: buffer)
            try found.hear(UnsafeBufferPointer(start: XCTUnwrap(buffer.floatChannelData?[0]), count: Int(buffer.frameLength)))
        }
        XCTAssertLessThan(found.worst, 0.001, "A click left its place", file: file, line: line)
        return found.seconds
    }

    /// The same question to the system's own reader, which knows nothing about how the file was written.
    private func systemClicks(_ url: URL, origin: Double) async throws -> [Int32: [Int]] {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        var result: [Int32: [Int]] = [:]
        for track in try await asset.loadTracks(withMediaType: .audio) {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false, AVNumberOfChannelsKey: 1])
            reader.add(output)
            XCTAssertTrue(reader.startReading())
            let rate = try await Double(track.load(.naturalTimeScale))
            var found = Clicks(rate: rate, start: origin)
            while let sample = output.copyNextSampleBuffer() {
                let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample)), count = CMSampleBufferGetNumSamples(sample)
                var values = [Float](repeating: 0, count: count)
                XCTAssertEqual(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 4, destination: &values), noErr)
                found.position = Int64((CMSampleBufferGetPresentationTimeStamp(sample).seconds * rate).rounded())
                values.withUnsafeBufferPointer { found.hear($0) }
            }
            XCTAssertEqual(reader.status, .completed)
            XCTAssertLessThan(found.worst, 0.001, "The system hears a click elsewhere")
            result[track.trackID] = found.seconds
        }
        return result
    }

    private struct Clicks {
        let rate: Double, start: Double
        var position: Int64 = 0, seconds: [Int] = [], worst = 0.0, last = -Double.infinity
        init(rate: Double, start: Double) { self.rate = rate; self.start = start }

        mutating func hear(_ samples: UnsafeBufferPointer<Float>) {
            for (index, sample) in samples.enumerated() where abs(sample) > 0.25 {
                let time = self.start + Double(self.position + Int64(index)) / self.rate
                if time - self.last > 0.5 {
                    self.seconds.append(Int(time.rounded())); self.worst = max(self.worst, abs(time - time.rounded()))
                }
                self.last = time
            }
            self.position += Int64(samples.count)
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = false
        var value: Bool { get { self.lock.withLock { self.stored } } set { self.lock.withLock { self.stored = newValue } } }
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PichiRecordingStream-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("tracks"), withIntermediateDirectories: true)
        return url
    }
}
