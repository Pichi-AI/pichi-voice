@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import XCTest
#if os(iOS)
@testable import PichiVoiceMobile
#else
@testable import FluidVoice_Debug
#endif

/// A recording is kept in numbered files. A file that never got sound must not use up a number, and a number that is
/// missing anyway must not cost the files around it. Real chunk writer, real session store, real files.
final class MeetingChunkNumberHoleTests: XCTestCase {
    private let frames = 480
    private var root = FileManager.default.temporaryDirectory

    override func setUpWithError() throws {
        self.root = FileManager.default.temporaryDirectory.appendingPathComponent("ChunkNumberHole-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: false, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.root)
    }

    /// The first packet of a file is refused after the file was created, the later ones are written. Then a normal Stop.
    func testARejectedFirstPacketTakesNoFileNumberOnBothTracks() async throws {
        let recording = try await self.start(.systemAudio)
        let microphone = try recording.writer(.microphone)
        let computer = try recording.writer(.applicationAudio)
        try await self.feed(microphone, at: 0)
        try await self.feed(microphone, at: 2, value: .nan)
        try await self.feed(microphone, at: 2.01)
        try await self.feed(computer, at: 0, value: .nan)
        try await self.feed(computer, at: 0.01)
        try await self.feed(computer, at: 2)

        let stopped = [await computer.stop(), await microphone.stop()]

        for track in stopped {
            XCTAssertEqual(track.chunks.map(\.sequence), [0, 1], track.kind.rawValue)
            #if os(iOS)
            // A phone has one source. The file has no place for another one, which then gets files of its own.
            let isInOneFile = track.kind == .microphone
            #else
            let isInOneFile = true
            #endif
            XCTAssertEqual(track.chunks.map(\.relativeFilePath), isInOneFile ? ["tracks/recording.mp4", "tracks/recording.mp4"]
                : ["tracks/applicationAudio/000000.caf", "tracks/applicationAudio/000001.caf"])
            XCTAssertEqual(track.health.droppedSampleCount, 1, "The refused packet is lost input: \(track.kind.rawValue)")
        }
        try await self.assertSavedAndLoaded(recording, stopped, framesPerTrack: 2 * self.frames)
    }

    /// A file that cannot even be created: a writer that masks voices refuses to open one for another format.
    func testAFileThatCannotBeCreatedTakesNoNumber() async throws {
        let recording = try await self.start(.inRoom)
        let writer = try recording.writer(.microphone, maskSavedVoices: true)
        try await self.feed(writer, at: 0, rate: 16_000)
        try await self.feed(writer, at: 2, rate: 48_000)
        try await self.feed(writer, at: 4, rate: 16_000)

        let stopped = await writer.stop()

        XCTAssertEqual(stopped.chunks.map(\.sequence), [0, 1])
        XCTAssertEqual(stopped.health.droppedSampleCount, 1)
        try await self.assertSavedAndLoaded(recording, [stopped], framesPerTrack: 2 * self.frames)
    }

    /// The app is killed after two files were closed, with a refused packet between them.
    func testRecoveryAfterAKillKeepsTheFilesAroundARefusedPacket() async throws {
        let recording = try await self.start(.inRoom)
        let writer = try recording.writer(.microphone)
        try await self.feed(writer, at: 0)
        try await self.feed(writer, at: 2, value: .nan)
        for index in 201..<401 { try await self.feed(writer, at: Double(index) / 100 + 0.000_001) }
        _ = await writer.beginSplice()
        let killed = try await self.copyOfTheDisk(writer)
        _ = await writer.stop()

        let recovered = try await MeetingSessionStore(rootDirectory: killed).loadRecoverable()

        let track = try XCTUnwrap(recovered.first?.audioTracks.first)
        XCTAssertEqual(track.chunks.map(\.sequence), [0, 1])
        let saved = try self.savedFrames(track, in: killed, recording.session.id)
        XCTAssertGreaterThan(saved, 90 * self.frames, "A killed app loses little more than the last second")
        XCTAssertLessThanOrEqual(saved, 201 * self.frames)
        XCTAssertEqual(track.health.droppedSampleCount, 1)
    }

    /// What an earlier build left after Stop: files 0 and 2, and no file 1.
    func testAnOlderRecordingWithAMissingNumberOpensWithAllItsSound() async throws {
        let recording = try await self.start(.systemAudio)
        let microphone = try recording.writer(.microphone, fileForEachChunk: true)
        let computer = try recording.writer(.applicationAudio, fileForEachChunk: true)
        for time in [0.0, 2, 4] { try await self.feed(microphone, at: time) }
        for time in [0.0, 2] { try await self.feed(computer, at: time) }
        _ = await computer.stop()
        let stopped = await microphone.stop()
        try self.loseSecondFile(of: stopped, in: recording.directory)
        let before = try self.files(in: recording.directory)
        var session = try await self.stored(recording)
        session.transcriptIsComplete = true
        try await recording.store.save(session)

        let loaded = try await MeetingSessionStore(rootDirectory: self.root).load(id: session.id)
        let reloaded = try await MeetingSessionStore(rootDirectory: self.root).load(id: session.id)

        let opened = try XCTUnwrap(loaded)
        let tracks = Dictionary(uniqueKeysWithValues: opened.audioTracks.map { ($0.kind, $0) })
        let damaged = try XCTUnwrap(tracks[.microphone])
        XCTAssertEqual(damaged.chunks.map(\.sequence), [0, 2], "Numbers stay with their files")
        XCTAssertEqual(try self.savedFrames(damaged, in: self.root, session.id), 2 * self.frames)
        XCTAssertEqual(damaged.health.droppedSampleCount, 1, "A missing file is lost sound")
        XCTAssertEqual(opened.transcriptIsComplete, false)
        XCTAssertEqual(tracks[.applicationAudio]?.chunks.map(\.sequence), [0, 1])
        XCTAssertEqual(tracks[.applicationAudio]?.health.droppedSampleCount, 0)
        XCTAssertEqual(reloaded, opened, "A second reading counts the loss once")
        XCTAssertEqual(try self.files(in: recording.directory), before, "No file of the person is renamed, changed or removed")
    }

    /// The same left over by a kill: no manifest lists the closed files, only their own records do.
    func testAnOlderKilledRecordingWithAMissingNumberIsRecovered() async throws {
        let recording = try await self.start(.inRoom)
        let writer = try recording.writer(.microphone, fileForEachChunk: true)
        for time in [0.0, 2, 4] { try await self.feed(writer, at: time) }
        _ = await writer.beginSplice()
        let killed = try await self.copyOfTheDisk(writer)
        let closed = await writer.stop()
        try self.loseSecondFile(of: closed, in: killed.appendingPathComponent(recording.session.id.uuidString))

        let recovered = try await MeetingSessionStore(rootDirectory: killed).loadRecoverable()

        let session = try XCTUnwrap(recovered.first)
        let track = try XCTUnwrap(session.audioTracks.first)
        XCTAssertEqual(track.chunks.map(\.sequence), [0, 2])
        XCTAssertEqual(try self.savedFrames(track, in: killed, session.id), 2 * self.frames)
        XCTAssertEqual(track.health.droppedSampleCount, 1)
        XCTAssertEqual(session.transcriptIsComplete, false)
    }

    /// A file that is already on disk under the next name is left alone, and the recording goes on in the one after it.
    func testAnOccupiedFileNameDoesNotStopTheRecording() async throws {
        let recording = try await self.start(.inRoom)
        let writer = try recording.writer(.microphone, fileForEachChunk: true)
        let foreign = recording.directory.appendingPathComponent("tracks/microphone/000001.caf")
        try Data("not ours".utf8).write(to: foreign)
        try await self.feed(writer, at: 0)
        try await self.feed(writer, at: 2)
        try await self.feed(writer, at: 4)

        let stopped = await writer.stop()

        XCTAssertEqual(stopped.chunks.map(\.sequence), [0, 2, 3])
        XCTAssertEqual(try Data(contentsOf: foreign), Data("not ours".utf8))
        try await self.assertSavedAndLoaded(recording, [stopped], framesPerTrack: 3 * self.frames)
    }

    func testFileNumbersMustRiseButMayHaveGaps() async throws {
        let recording = try await self.start(.inRoom)
        let writer = try recording.writer(.microphone)
        try await self.feed(writer, at: 0)
        try await self.feed(writer, at: 2)
        let stopped = await writer.stop()
        var session = recording.session
        session.state = .processing

        for (numbers, accepted) in [([0, 1], true), ([0, 7], true), ([3, 4], true), ([1, 0], false), ([1, 1], false), ([-1, 0], false)] {
            var track = stopped
            for index in track.chunks.indices { track.chunks[index].sequence = numbers[index] }
            session.audioTracks = [track]
            if accepted {
                XCTAssertNoThrow(try session.validateForPersistence(), "\(numbers)")
            } else {
                XCTAssertThrowsError(try session.validateForPersistence(), "\(numbers)") {
                    XCTAssertEqual($0 as? MeetingModelValidationError, .invalidChunkSequence)
                }
            }
        }
    }

    // MARK: - Recording

    private struct Recording {
        let store: MeetingSessionStore
        let session: MeetingSession
        let directory: URL

        func writer(_ kind: MeetingAudioTrackKind, maskSavedVoices: Bool = false, fileForEachChunk: Bool = false) throws -> MeetingAudioChunkWriter {
            func make() throws -> MeetingAudioChunkWriter {
                try MeetingAudioChunkWriter(
                    track: XCTUnwrap(self.session.audioTracks.first { $0.kind == kind }),
                    sessionDirectory: self.directory,
                    chunkDuration: 60,
                    eventHandler: { _ in },
                    maskSavedVoices: maskSavedVoices
                )
            }
            return try fileForEachChunk ? .withAFileForEachChunk(in: self.directory, make) : make()
        }
    }

    private func start(_ mode: MeetingCaptureMode) async throws -> Recording {
        let store = MeetingSessionStore(rootDirectory: self.root)
        var session = MeetingSession(
            id: UUID(),
            configuration: MeetingCaptureConfiguration(
                mode: mode,
                title: "Synthetic",
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "synthetic", displayName: "Synthetic")
            ),
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
        let kinds: [MeetingAudioTrackKind] = mode == .inRoom ? [.microphone] : [.applicationAudio, .microphone]
        session.audioTracks = kinds.map {
            MeetingAudioTrack(
                id: UUID(),
                kind: $0,
                sourceIdentifier: "synthetic",
                sourceDisplayName: "Synthetic",
                format: nil,
                timebase: session.timebase,
                health: .waiting,
                chunks: []
            )
        }
        session.state = .recording
        try await store.create(session)
        return try await Recording(store: store, session: session, directory: store.sessionDirectory(for: session.id))
    }

    /// One packet, consumed before the call returns.
    private func feed(_ writer: MeetingAudioChunkWriter, at seconds: Double, value: Float = 0.25, rate: Double = 48_000) async throws {
        XCTAssertTrue(try writer.enqueue(self.sample(at: seconds, value: value, rate: rate)))
        _ = await writer.snapshot()
    }

    /// The recording's folder as a killed process would leave it, taken once the journal has written everything.
    private func copyOfTheDisk(_ writer: MeetingAudioChunkWriter) async throws -> URL {
        try await writer.updateTrackMetadata { _ in }
        let copy = self.root.appendingPathExtension("killed")
        try FileManager.default.copyItem(at: self.root, to: copy)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: copy) }
        return copy
    }

    /// An earlier build gave a number to a file that never got sound: only its start was noted.
    private func loseSecondFile(of track: MeetingAudioTrack, in directory: URL) throws {
        let lost = try XCTUnwrap(track.chunks.first { $0.sequence == 1 })
        try FileManager.default.removeItem(at: directory.appendingPathComponent(lost.relativeFilePath))
        for record in ["capture", "checkpoint", "terminal"] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("chunk-ledger/\(lost.id.uuidString).\(record).json"))
        }
        let manifest = directory.appendingPathComponent("tracks/\(track.kind.rawValue)/track.json")
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        var header = try decoder.decode(MeetingAudioTrack.self, from: Data(contentsOf: manifest))
        header.chunks.removeAll { $0.id == lost.id }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(header).write(to: manifest)
    }

    // MARK: - Checking

    private func stored(_ recording: Recording) async throws -> MeetingSession {
        let session = try await recording.store.load(id: recording.session.id)
        return try XCTUnwrap(session)
    }

    private func assertSavedAndLoaded(
        _ recording: Recording,
        _ stopped: [MeetingAudioTrack],
        framesPerTrack: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        var session = recording.session
        session.state = .processing
        session.audioTracks = stopped.sorted { $0.kind.rawValue < $1.kind.rawValue }
        try await recording.store.save(session)
        let loaded = try await MeetingSessionStore(rootDirectory: self.root).load(id: session.id)
        let tracks = try XCTUnwrap(loaded?.audioTracks, file: file, line: line)
        XCTAssertEqual(tracks.map(\.kind), session.audioTracks.map(\.kind), file: file, line: line)
        for (track, expected) in zip(tracks, session.audioTracks) {
            XCTAssertEqual(track.chunks.map(\.sequence), expected.chunks.map(\.sequence), file: file, line: line)
            XCTAssertEqual(try self.savedFrames(track, in: self.root, session.id), framesPerTrack, file: file, line: line)
        }
    }

    private func savedFrames(_ track: MeetingAudioTrack, in root: URL, _ id: MeetingSessionID) throws -> Int {
        let directory = root.appendingPathComponent(id.uuidString)
        return try track.chunks.reduce(0) { total, chunk in
            XCTAssertEqual(chunk.finalizationState, .finalized)
            return try total + Int(chunk.storedSound.open(at: chunk.fileURL(relativeTo: directory)).length)
        }
    }

    private func files(in directory: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: directory.appendingPathComponent("tracks").path)
            where name.hasSuffix(".caf")
        {
            files[name] = try Data(contentsOf: directory.appendingPathComponent("tracks/\(name)"))
        }
        return files
    }

    private func sample(at seconds: Double, value: Float, rate: Double) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: true))
        let bytes = [Float](repeating: value, count: self.frames).withUnsafeBytes { Data($0) }
        var block: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        ), noErr)
        let blockBuffer = try XCTUnwrap(block)
        XCTAssertEqual(bytes.withUnsafeBytes { raw in
            raw.baseAddress.map { CMBlockBufferReplaceDataBytes(with: $0, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: bytes.count) } ?? -1
        }, noErr)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
            presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: CMTimeScale(rate)),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: format.formatDescription,
            sampleCount: self.frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample
        ), noErr)
        return try XCTUnwrap(sample)
    }
}
