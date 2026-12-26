import AVFoundation
import CoreMedia
import CryptoKit
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Closed-capture recovery after a crash between publication of the final CAF and the index update.
final class PichiMeetingCaptureRecoveryTests: XCTestCase {
    private let finalPath = "tracks/microphone/000001.caf"
    private let partialPath = "tracks/microphone/000001.recovery.partial.caf"
    private let frames = 480

    func testPublishedFinalFileIsRecoveredEvenWhenPartialPathMetadataIsMalformed() throws {
        let root = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        try self.publishFinalCapture(in: root)
        let finalURL = root.appendingPathComponent(self.finalPath)
        let before = try Data(contentsOf: finalURL)
        var identity = stat(); XCTAssertEqual(lstat(finalURL.path, &identity), 0)

        for malformed in ["../escape.partial.caf", "/etc/escape.partial.caf", "tracks/../x.partial.caf", "no-extension"] {
            let chunk = self.chunk(partialPath: malformed)
            let recovered = try MeetingAudioFilePCMChunkSink.recoverClosedCapture(chunk, in: root)

            XCTAssertEqual(recovered.relativeFilePath, self.finalPath, malformed)
            XCTAssertEqual(recovered.frameCount, Int64(self.frames), malformed)
            XCTAssertEqual(recovered.byteCount, Int64(before.count), malformed)
            XCTAssertEqual(recovered.sha256, SHA256.hash(data: before).map { String(format: "%02x", $0) }.joined(), malformed)
        }
        var after = stat(); XCTAssertEqual(lstat(finalURL.path, &after), 0)
        XCTAssertEqual(try Data(contentsOf: finalURL), before, "recovery must not rewrite the published recording")
        XCTAssertEqual(after.st_ino, identity.st_ino)
        XCTAssertEqual(after.st_mtimespec.tv_sec, identity.st_mtimespec.tv_sec)
    }

    func testMalformedPartialPathWithoutPublishedFileStillFails() throws {
        let root = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let chunk = self.chunk(partialPath: "../escape.partial.caf")

        XCTAssertThrowsError(try MeetingAudioFilePCMChunkSink.recoverClosedCapture(chunk, in: root)) { error in
            XCTAssertEqual(error as? MeetingPCMSinkError, .invalidRelativePath("../escape.partial.caf"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(self.finalPath).path))
    }

    func testADirectoryInPlaceOfThePartialCaptureIsAPermanentRejection() throws {
        let root = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let partial = root.appendingPathComponent(self.partialPath)
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)

        XCTAssertThrowsError(try MeetingAudioFilePCMChunkSink.recoverClosedCapture(self.chunk(partialPath: self.partialPath), in: root)) { error in
            XCTAssertEqual((error as? MeetingPCMSinkError)?.isPermanentRecoveryRejection, true, "\(error)")
        }
        var info = stat(); XCTAssertEqual(lstat(partial.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFDIR, "Recovery keeps what it rejects")
    }

    func testACaptureInAnotherFormatThanItsExtentIsAPermanentRejection() throws {
        // The extent records 48 kHz mono: a different rate and a different channel count are both foreign.
        for (sampleRate, channels) in [(16_000.0, AVAudioChannelCount(1)), (48_000.0, AVAudioChannelCount(2))] {
            let root = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: root) }
            let other = "tracks/microphone/other.caf"
            try self.publishFinalCapture(in: root, path: other, sampleRate: sampleRate, channels: channels)
            let partial = root.appendingPathComponent(self.partialPath)
            try FileManager.default.moveItem(at: root.appendingPathComponent(other), to: partial)
            let before = try Data(contentsOf: partial)

            XCTAssertThrowsError(try MeetingAudioFilePCMChunkSink.recoverClosedCapture(self.chunk(partialPath: self.partialPath), in: root)) { error in
                XCTAssertEqual((error as? MeetingPCMSinkError)?.isPermanentRecoveryRejection, true, "\(sampleRate) Hz x \(channels): \(error)")
            }
            XCTAssertEqual(try Data(contentsOf: partial), before, "Recovery keeps what it rejects")
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(self.finalPath).path))
        }
    }

    func testACaptureWhosePartialAndFinalFilesAreBothGoneIsAPermanentRejection() throws {
        let root = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        // Publication renames the partial atomically, so with neither file present nothing can bring it back.
        XCTAssertThrowsError(try MeetingAudioFilePCMChunkSink.recoverClosedCapture(self.chunk(partialPath: self.partialPath), in: root)) { error in
            XCTAssertEqual((error as? MeetingPCMSinkError)?.isPermanentRecoveryRejection, true, "\(error)")
        }
    }

    func testReloadFailsAChunkWhosePartialCaptureIsADirectoryAndKeepsTheDirectory() async throws {
        let root = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingSessionStore(rootDirectory: root)
        var session = MeetingSession(
            id: UUID(),
            configuration: MeetingCaptureConfiguration(
                mode: .inRoom, title: "Directory partial",
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "m", displayName: "M")
            ),
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
        var chunk = self.chunk(partialPath: self.partialPath)
        chunk.sequence = 0
        chunk.captureAnalysisAsset?.presence = .partial
        let track = MeetingAudioTrack(
            id: UUID(), kind: .microphone, sourceIdentifier: "m", sourceDisplayName: "M", format: nil,
            timebase: session.timebase, health: .waiting, chunks: [chunk]
        )
        session.audioTracks = [track]
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        let header = directory.appendingPathComponent("tracks/microphone/track.json")
        try FileManager.default.createDirectory(at: header.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(track).write(to: header)
        let partial = directory.appendingPathComponent(self.partialPath)
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)

        let loaded = try await store.load(id: session.id)

        XCTAssertEqual(
            loaded?.audioTracks.first?.chunks.first?.finalizationState,
            .failed,
            "No writer can turn a directory into this capture, so it must not stay writing on every reload"
        )
        var info = stat(); XCTAssertEqual(lstat(partial.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFDIR, "Recovery keeps what it rejects")
    }

    /// A killed process closes nothing: the last file has neither a capsule nor a capture record, only the intent of its
    /// chunk. The next launch still gets every packet that was written, at its place on the recording's clock.
    func testTheOpenFileOfAKilledRecordingComesBackWithAllItsSound() async throws {
        for policy in [nil, MeetingRecordingTimePolicy.hostMonotonicV1] {
            let running = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: running) }
            let left = running.appendingPathExtension("killed"); defer { try? FileManager.default.removeItem(at: left) }
            let store = MeetingSessionStore(rootDirectory: running)
            var session = MeetingSession(id: UUID(), configuration: MeetingCaptureConfiguration(mode: .inRoom, title: "Killed",
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "m", displayName: "M")),
                timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                    firstPresentationTime: nil, recordingTimePolicy: policy))
            let track = MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "m", sourceDisplayName: "M", format: nil,
                timebase: session.timebase, health: .waiting, chunks: [])
            session.state = .recording
            session.audioTracks = [track]
            try await store.create(session)
            let directory = try await store.sessionDirectory(for: session.id)
            let writer = try MeetingAudioChunkWriter.withAFileForEachChunk(in: directory) {
                try MeetingAudioChunkWriter(track: track, sessionDirectory: directory, chunkDuration: 60) { _ in }
            }
            // One second, a pause that begins a new file, then a second and a half: that file is still open.
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: true))
            for packet in Array(0..<100) + Array(300..<450) {
                XCTAssertTrue(try writer.enqueue(self.sampleBuffer(format: format, at: CMTime(value: Int64(100_00 + packet), timescale: 100))))
            }
            _ = await writer.snapshot()
            // The journal writes on a queue of its own: the disk is copied when it has nothing left to write.
            let ledger = MeetingAudioChunkLedgerStore(sessionDirectory: directory)
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            func isWritten() throws -> Bool {
                guard let open = try ledger.readIntents().first(where: { $0.sequence == 1 }),
                      let closed = try ledger.readCaptures(trackID: track.id, kind: .microphone).first else { return false }
                return try ledger.readCheckpoint(for: open.chunkID)?.writtenFrames == 48_000 && ledger.readTerminal(for: closed.id) != nil
            }
            while try !isWritten(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(try isWritten())
            try FileManager.default.copyItem(at: running, to: left)

            // Reading a recording never takes a file that may still be written.
            let next = MeetingSessionStore(rootDirectory: left)
            let read = try await next.load(id: session.id)
            XCTAssertEqual(read?.audioTracks.first?.chunks.filter { $0.finalizationState == .finalized }.map(\.sequence), [0])
            XCTAssertEqual(try self.openFiles(in: left, session.id).count, 1)

            let recovered = try await next.loadRecoverable()
            let chunks = try XCTUnwrap(recovered.first?.audioTracks.first?.chunks)
            XCTAssertEqual(chunks.map(\.sequence), [0, 1])
            XCTAssertEqual(chunks.map(\.finalizationState), [.finalized, .finalized])
            XCTAssertEqual(chunks.map { $0.captureAnalysisAsset?.frameCount }, [48_000, 72_000])
            for (chunk, (start, end)) in zip(chunks, [(100.0, 101.0), (103.0, 104.5)]) {
                XCTAssertEqual(chunk.presentationStart.seconds, start, accuracy: 0.000_001)
                XCTAssertEqual(chunk.presentationEnd.seconds, end, accuracy: 0.000_001)
            }
            let last = try XCTUnwrap(chunks.last)
            if policy == nil { XCTAssertNil(last.clockMapping) } else { XCTAssertNoThrow(try MeetingHostClockMapping.validated(chunk: last)) }
            XCTAssertEqual(try self.openFiles(in: left, session.id), [])

            // The same sound as in the recording that went on and was stopped.
            let stopped = await writer.stop()
            let whole = try stopped.chunks.map { try self.samples(at: $0.fileURL(relativeTo: directory)) }
            let restored = left.appendingPathComponent(session.id.uuidString)
            XCTAssertEqual(try chunks.map { try self.samples(at: $0.fileURL(relativeTo: restored)) }, whole)
            let again = try await MeetingSessionStore(rootDirectory: left).load(id: session.id)
            XCTAssertEqual(again?.audioTracks.first?.chunks, chunks)

            // The launch that took the file was killed as well, right after it had renamed the file.
            session.audioTracks[0].chunks = []
            try await next.save(session)
            let record = restored.appendingPathComponent("chunk-ledger/\(last.id.uuidString).capture.json")
            try FileManager.default.removeItem(at: record)
            let third = try await MeetingSessionStore(rootDirectory: left).loadRecoverable()
            XCTAssertEqual(third.first?.audioTracks.first?.chunks, chunks)
        }
    }

    /// The first packet of a file can be refused, and its number stays free. What was saved before must survive that.
    func testAnOpenFileWithAMissingOneBeforeItIsTakenAndTheMissingOneCounted() async throws {
        let root = try self.makeDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingSessionStore(rootDirectory: root)
        var session = MeetingSession(id: UUID(), configuration: MeetingCaptureConfiguration(mode: .inRoom, title: "Missing",
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "m", displayName: "M")),
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        let track = MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "m", sourceDisplayName: "M", format: nil,
            timebase: session.timebase, health: .waiting, chunks: [])
        session.state = .recording
        session.audioTracks = [track]
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        let writer = try MeetingAudioChunkWriter.withAFileForEachChunk(in: directory) {
                try MeetingAudioChunkWriter(track: track, sessionDirectory: directory, chunkDuration: 60) { _ in }
            }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: true))
        for packet in 0..<100 {
            XCTAssertTrue(try writer.enqueue(self.sampleBuffer(format: format, at: CMTime(value: Int64(packet), timescale: 100))))
        }
        let saved = await writer.stop().chunks
        XCTAssertEqual(saved.map(\.sequence), [0])

        // Number 1 was given up without sound, number 2 was open when the process was killed.
        let sink = MeetingAudioFilePCMChunkSink(sessionDirectory: directory)
        try sink.begin(relativeFilePath: "tracks/microphone/000002.caf", format: format)
        _ = try sink.append(self.sampleBuffer(format: format, at: CMTime(value: 3, timescale: 1)))
        let open = try XCTUnwrap(sink.partialRelativeFilePath)
        try sink.sealForRecovery()
        try MeetingAudioChunkLedgerStore(sessionDirectory: directory).writeIntent(.init(chunkID: UUID(), sequence: 2,
            canonicalStart: .init(value: 3, timescale: 1), producerEpoch: 0,
            sourceFormat: .init(codec: "lpcm-f32", sampleRate: 48_000, channelCount: 1, bitRate: nil),
            partialRelativeFilePath: open, createdAt: Date()))

        let recovered = try await MeetingSessionStore(rootDirectory: root).loadRecoverable()
        let result = try XCTUnwrap(recovered.first), chunks = try XCTUnwrap(result.audioTracks.first).chunks
        XCTAssertEqual(chunks.map(\.sequence), [0, 2])
        XCTAssertEqual(chunks.first, saved.first)
        XCTAssertEqual(chunks.last?.finalizationState, .finalized, "The sound of the cut file is kept")
        XCTAssertGreaterThan(try XCTUnwrap(result.audioTracks.first).health.droppedSampleCount, 0, "The missing file is lost input")
        XCTAssertNotEqual(result.transcriptIsComplete, true)
    }

    private func openFiles(in root: URL, _ id: UUID) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("\(id.uuidString)/tracks/microphone").path)
            .filter { $0.hasSuffix(".partial.caf") }
    }

    private func samples(at url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        return try Array(UnsafeBufferPointer(start: XCTUnwrap(buffer.floatChannelData?[0]), count: Int(buffer.frameLength)))
    }

    private func chunk(partialPath: String) -> MeetingAudioChunk {
        let asset = MeetingAudioAsset(
            role: .captureAnalysis, encoding: .linearPCMFloat32CAFV1, presence: .ready,
            relativeFilePath: partialPath, byteCount: 0, sha256: "", sampleRate: 48_000, channelCount: 1, frameCount: Int64(self.frames)
        )
        return MeetingAudioChunk(
            id: UUID(), sequence: 1, relativeFilePath: self.finalPath,
            presentationStart: MeetingMediaTime(value: 0, timescale: 1000),
            presentationEnd: MeetingMediaTime(value: 10, timescale: 1000),
            discontinuities: [], sha256: "", byteCount: 0, finalizationState: .writing,
            audioSchemaVersion: 2, captureAnalysisAsset: asset
        )
    }

    private func publishFinalCapture(
        in root: URL,
        path: String? = nil,
        sampleRate: Double = 48_000,
        channels: AVAudioChannelCount = 1
    ) throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: channels, interleaved: true))
        let sink = MeetingAudioFilePCMChunkSink(sessionDirectory: root)
        try sink.begin(relativeFilePath: path ?? self.finalPath, format: format)
        _ = try sink.append(self.sampleBuffer(format: format))
        _ = try sink.finalize().get()
    }

    private func sampleBuffer(format: AVAudioFormat, at time: CMTime = .zero) throws -> CMSampleBuffer {
        let bytes = (0..<self.frames * Int(format.channelCount)).map { Float($0 % 100) / 100 }.withUnsafeBytes { Data($0) }
        var block: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        ), noErr)
        let blockBuffer = try XCTUnwrap(block)
        XCTAssertEqual(bytes.withUnsafeBytes { raw in
            raw.baseAddress.map { CMBlockBufferReplaceDataBytes(with: $0, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: bytes.count) } ?? -1
        }, noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(format.sampleRate)), presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: format.formatDescription,
            sampleCount: self.frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample
        ), noErr)
        return try XCTUnwrap(sample)
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PichiCaptureRecovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
        return url
    }
}
