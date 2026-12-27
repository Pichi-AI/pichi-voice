@preconcurrency import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import os
import XCTest

/// A call that is written into one compressed file by the real recorder: stopped, killed in the middle, and opened by
/// the real store. The microphone holds one tone, the computer's sound another, so nobody can mix them up.
final class MeetingRecordingRecoveryTests: XCTestCase {
    private static let tones: [MeetingAudioTrackKind: Double] = [.microphone: 440, .applicationAudio: 1000]
    private static let rate = 48_000

    func testAStoppedCallIsOneOrdinaryFileWithBothSources() async throws {
        let call = try await self.start(); defer { try? FileManager.default.removeItem(at: call.root) }
        try await self.speak(call)
        let stopped = [await call.computer.stop(), await call.microphone.stop()]
        var session = call.session
        session.state = .processing
        session.audioTracks = stopped
        try await call.store.save(session)

        let loaded = try await MeetingSessionStore(rootDirectory: call.root).load(id: session.id)
        let opened = try XCTUnwrap(loaded)
        XCTAssertEqual(try self.soundFiles(in: call.directory), ["tracks/recording.mp4"])
        try self.assertSound(of: opened, in: call.directory, endingAt: 10...10)
        let manifest = try self.manifest(opened, in: call.directory)
        for track in manifest.tracks {
            for epoch in track.epochs {
                let sound = try await MeetingEpochAudioMaterializer().materialize(epoch: epoch, track: track, manifest: manifest, sessionDirectory: call.directory)
                XCTAssertGreaterThan(sound.samples.count, 3 * 16_000)
                self.assertTone(sound.samples, rate: 16_000, of: track.kind)
            }
        }
        // Any player of the system finds the same two tracks.
        let asset = AVURLAsset(url: call.directory.appendingPathComponent("tracks/recording.mp4"))
        let tracks = try await asset.loadTracks(withMediaType: .audio), duration = try await asset.load(.duration)
        XCTAssertEqual(tracks.count, 2)
        XCTAssertEqual(duration.seconds, 10, accuracy: 0.1)
    }

    /// A capture that fails to start, or a window that closes, can let go of a writer that still has sound to write.
    func testAWriterThatNobodyHoldsStillWritesWhatItAccepted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LetGo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
        defer { try? FileManager.default.removeItem(at: root) }
        let isWaiting = DispatchSemaphore(value: 0), last = self.expectation(description: "The last sound is written")
        weak var writer: MeetingAudioChunkWriter?
        func fill() throws {
            let held = try MeetingAudioChunkWriter(
                track: .init(id: UUID(), kind: .microphone, sourceIdentifier: "s", sourceDisplayName: "S", format: nil,
                             timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil),
                             health: .waiting, chunks: []),
                sessionDirectory: root, chunkDuration: 60, eventHandler: { _ in })
            writer = held
            XCTAssertTrue(try held.enqueue(self.sample(0, .microphone), onConsumed: { isWaiting.wait() }))
            for tenth in 1..<29 { XCTAssertTrue(try held.enqueue(self.sample(tenth, .microphone))) }
            XCTAssertTrue(try held.enqueue(self.sample(29, .microphone), onConsumed: { last.fulfill() }))
        }
        try fill()
        isWaiting.signal()
        await self.fulfillment(of: [last], timeout: 10)
        let deadline = Date().addingTimeInterval(10)
        // The reference is gone before the last work of the writer, which finishes the file.
        while writer != nil || MeetingRecordingStream.isOpen(in: root), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(writer)
        let (file, contents) = try MeetingRecordingLibrary.open(MeetingRecordingStream.url(in: root))
        close(file)
        XCTAssertTrue(contents.isFinished)
        XCTAssertGreaterThanOrEqual(contents.lastFrame(of: 2), Int64(3 * Self.rate))
    }

    /// Nothing is closed when a process is killed or the power goes. The second round loses every other file as well.
    func testAKilledCallComesBackUpToItsLastSeconds() async throws {
        for fileAlone in [false, true] {
            let call = try await self.start(); defer { try? FileManager.default.removeItem(at: call.root) }
            try await self.speak(call)
            let left = call.root.appendingPathExtension("killed"); defer { try? FileManager.default.removeItem(at: left) }
            // The journal replaces its small files all the time. One that goes while the folder is copied is no part of this.
            _ = await call.computer.snapshot(); _ = await call.microphone.snapshot()
            for attempt in 0... {
                do { try FileManager.default.copyItem(at: call.root, to: left); break } catch {
                    guard attempt < 20 else { throw error }
                    try? FileManager.default.removeItem(at: left)
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
            let directory = left.appendingPathComponent(call.session.id.uuidString)
            if fileAlone {
                for path in ["chunk-ledger", "tracks/microphone", "tracks/applicationAudio"] {
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent(path))
                }
            }

            let working = directory.appendingPathComponent(MeetingSoundFile.prefix + "left.caf")
            try Data("left by the analysis".utf8).write(to: working)

            let recovered = try await MeetingSessionStore(rootDirectory: left).loadRecoverable()
            XCTAssertFalse(FileManager.default.fileExists(atPath: working.path))
            let session = try XCTUnwrap(recovered.first)
            try self.assertSound(of: session, in: directory, endingAt: 7.5...10)
            XCTAssertTrue(try MeetingRecordingLibrary.open(MeetingRecordingStream.url(in: directory)).contents.isFinished)

            let bytes = try Data(contentsOf: MeetingRecordingStream.url(in: directory))
            let again = try await MeetingSessionStore(rootDirectory: left).load(id: session.id)
            XCTAssertEqual(again?.audioTracks.map(\.chunks), session.audioTracks.map(\.chunks))
            XCTAssertEqual(try Data(contentsOf: MeetingRecordingStream.url(in: directory)), bytes, "A recovered file is not written again")
            _ = await call.computer.stop(); _ = await call.microphone.stop()
        }
    }

    /// Killed just after a part was closed: its record says how much was captured, and the file holds less.
    /// The recording says so from then on, also when the recovery itself is cut off before it saves the recording's entry.
    func testAPartWhoseEndNeverReachedTheDiskIsNotCalledComplete() async throws {
        let call = try await self.start(); defer { try? FileManager.default.removeItem(at: call.root) }
        try await self.speak(call)
        // The file as a killed process leaves it: the last sound is still in memory.
        let file = MeetingRecordingStream.url(in: call.directory), onDisk = try Data(contentsOf: file)
        _ = await call.computer.stop(); _ = await call.microphone.stop()
        try onDisk.write(to: file, options: .atomic)
        let ledger = MeetingAudioChunkLedgerStore(sessionDirectory: call.directory), track = try XCTUnwrap(call.session.audioTracks.first)
        // The part's record, written when it was closed and before its last packets were found on the disk.
        var captured = try XCTUnwrap(ledger.readCaptures(trackID: track.id, kind: track.kind).last)
        let frames = try XCTUnwrap(captured.captureAnalysisAsset?.frameCount)
        captured.finalizationState = .writing; captured.sha256 = ""; captured.byteCount = 0
        captured.captureAnalysisAsset?.presence = .partial
        captured.captureAnalysisAsset?.sha256 = nil; captured.captureAnalysisAsset?.byteCount = 0
        // The list of parts as it was before the end of the call.
        let list = call.directory.appendingPathComponent("tracks/\(track.kind.rawValue)/track.json")
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(track).write(to: list, options: .atomic)
        try ledger.writeCapture(.init(trackID: track.id, kind: track.kind, chunk: captured))

        let entry = call.directory.appendingPathComponent("session.json"), before = try Data(contentsOf: entry)
        for pass in 0..<2 {
            let recovered = try await MeetingSessionStore(rootDirectory: call.root).loadRecoverable()
            let session = try XCTUnwrap(recovered.first)
            let computer = try XCTUnwrap(session.audioTracks.first { $0.id == track.id })
            XCTAssertEqual(computer.health.droppedSampleCount, 1, "pass \(pass)")
            let left = try XCTUnwrap(computer.chunks.first?.captureAnalysisAsset?.frameCount)
            XCTAssertTrue((frames - Int64(Self.rate) * 5 / 2..<frames).contains(left), "\(left) of \(frames)")
            XCTAssertEqual(computer.chunks.map(\.finalizationState), [.finalized])
            if pass == 0 { XCTAssertEqual(session.transcriptIsComplete, false) }
            let again = try await MeetingSessionStore(rootDirectory: call.root).load(id: session.id)
            XCTAssertEqual(again?.audioTracks.map(\.health.droppedSampleCount), session.audioTracks.map(\.health.droppedSampleCount))
            try before.write(to: entry, options: .atomic)
        }
    }

    /// A recording is never refused because something else has the file's name.
    func testAnotherFileUnderTheNameIsLeftAloneAndTheSoundIsKeptBesideIt() async throws {
        let foreign = Data("not a recording".utf8)
        let call = try await self.start(taken: foreign); defer { try? FileManager.default.removeItem(at: call.root) }
        try await self.speak(call)
        var session = call.session
        session.audioTracks = [await call.computer.stop(), await call.microphone.stop()]
        XCTAssertEqual(try Data(contentsOf: MeetingRecordingStream.url(in: call.directory)), foreign)
        XCTAssertTrue(session.audioTracks.flatMap(\.chunks).allSatisfy { $0.relativeFilePath.hasSuffix(".caf") })
        try self.assertSound(of: session, in: call.directory, endingAt: 10...10)
    }

    /// The one file turns out to be unusable only at the first sound. No sound is lost: it goes into files of its own.
    func testARecordingWhoseOneFileFailsGoesOnInSeparateFiles() async throws {
        let call = try await self.start(); defer { try? FileManager.default.removeItem(at: call.root) }
        let url = MeetingRecordingStream.url(in: call.directory), foreign = Data("not a recording".utf8)
        try foreign.write(to: url)
        try await self.speak(call)
        var session = call.session
        session.audioTracks = [await call.computer.stop(), await call.microphone.stop()]
        XCTAssertEqual(try Data(contentsOf: url), foreign)
        XCTAssertTrue(session.audioTracks.flatMap(\.chunks).allSatisfy { $0.relativeFilePath.hasSuffix(".caf") })
        XCTAssertEqual(session.audioTracks.map(\.health.droppedSampleCount), [0, 0])
        try self.assertSound(of: session, in: call.directory, endingAt: 10...10)
    }

    /// The disk fills up after five seconds and stays full. The user hears of it, the saved part stays usable, and the
    /// recording does not claim to be complete.
    func testAFullDiskAtTheEndIsNeverCalledComplete() async throws {
        let isFull = OSAllocatedUnfairLock(initialState: false), failures = OSAllocatedUnfairLock(initialState: 0)
        let call = try await self.start(); defer { try? FileManager.default.removeItem(at: call.root) }
        _ = await call.computer.stop(); _ = await call.microphone.stop()
        let stream = try XCTUnwrap(MeetingRecordingStream.attach(sessionDirectory: call.directory, writeHook: { _ in isFull.withLock { $0 } ? ENOSPC : nil }))
        let track = try XCTUnwrap(call.session.audioTracks.last)
        let writer = try MeetingAudioChunkWriter(track: track, sessionDirectory: call.directory, chunkDuration: 60, eventHandler: {
            if case .interrupted(.writerFailure, _, _) = $0 { failures.withLock { $0 += 1 } }
        })
        for tenth in 0..<100 {
            if tenth == 50 { isFull.withLock { $0 = true } }
            XCTAssertTrue(try writer.enqueue(self.sample(tenth, .microphone)), "Capture goes on")
            _ = await writer.snapshot()
        }
        XCTAssertEqual(failures.withLock { $0 }, 1, "Told once, not for every packet")
        let stopped = await writer.stop()
        XCTAssertThrowsError(try stream.detach())

        XCTAssertGreaterThan(stopped.health.droppedSampleCount, 0)
        let chunk = try XCTUnwrap(stopped.chunks.first)
        XCTAssertEqual(stopped.chunks.count, 1)
        XCTAssertEqual(chunk.finalizationState, .finalized)
        XCTAssertTrue((3.9...5.1).contains(chunk.presentationEnd.seconds), "\(chunk.presentationEnd.seconds)")
        let sound = try chunk.storedSound.open(at: chunk.fileURL(relativeTo: call.directory))
        XCTAssertEqual(Double(sound.length) / Double(Self.rate), chunk.presentationEnd.seconds, accuracy: 0.001)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let list = try decoder.decode(MeetingAudioTrack.self, from: Data(contentsOf: call.directory.appendingPathComponent("tracks/microphone/track.json")))
        XCTAssertEqual(list.health.droppedSampleCount, stopped.health.droppedSampleCount, "Also in what is read after a crash")
    }

    /// The disk refuses for a moment around Stop and then takes everything. Nothing is shortened or called lost.
    func testADiskThatIsBusyAtTheEndLosesNothing() async throws {
        let isFull = OSAllocatedUnfairLock(initialState: false)
        let call = try await self.start(); defer { try? FileManager.default.removeItem(at: call.root) }
        _ = await call.computer.stop(); _ = await call.microphone.stop()
        let stream = try XCTUnwrap(MeetingRecordingStream.attach(sessionDirectory: call.directory, writeHook: { _ in isFull.withLock { $0 } ? ENOSPC : nil }))
        let writer = try MeetingAudioChunkWriter(track: XCTUnwrap(call.session.audioTracks.last), sessionDirectory: call.directory, chunkDuration: 60, eventHandler: { _ in })
        for tenth in 0..<60 {
            if tenth == 30 { isFull.withLock { $0 = true } }
            XCTAssertTrue(try writer.enqueue(self.sample(tenth, .microphone)))
            _ = await writer.snapshot()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) { isFull.withLock { $0 = false } }
        let stopped = await writer.stop()
        try stream.detach()
        XCTAssertEqual(stopped.health.droppedSampleCount, 0)
        XCTAssertEqual(stopped.chunks.map(\.finalizationState), [.finalized])
        XCTAssertEqual(try XCTUnwrap(stopped.chunks.first).presentationEnd.seconds, 6, accuracy: 0.001)
    }

    // MARK: Recording

    private struct Call {
        let root: URL, directory: URL
        let store: MeetingSessionStore
        let session: MeetingSession
        let microphone: MeetingAudioChunkWriter, computer: MeetingAudioChunkWriter
    }

    private func start(taken: Data? = nil) async throws -> Call {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OneFileCall-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
        let store = MeetingSessionStore(rootDirectory: root)
        var session = MeetingSession(id: UUID(), configuration: MeetingCaptureConfiguration(mode: .systemAudio, title: "Synthetic",
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "m", displayName: "M")),
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        session.audioTracks = [MeetingAudioTrackKind.applicationAudio, .microphone].map {
            MeetingAudioTrack(id: UUID(), kind: $0, sourceIdentifier: "s", sourceDisplayName: "S", format: nil, timebase: session.timebase,
                              health: .waiting, chunks: [])
        }
        session.state = .recording
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        if let taken {
            let url = MeetingRecordingStream.url(in: directory)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try taken.write(to: url)
        }
        let writers = try session.audioTracks.map {
            try MeetingAudioChunkWriter(track: $0, sessionDirectory: directory, chunkDuration: 60, eventHandler: { _ in })
        }
        return Call(root: root, directory: directory, store: store, session: session, microphone: writers[1], computer: writers[0])
    }

    /// Ten seconds of a call. The microphone is away from the fourth second to the sixth.
    private func speak(_ call: Call) async throws {
        for tenth in 0..<100 {
            XCTAssertTrue(try call.computer.enqueue(self.sample(tenth, .applicationAudio)))
            if !(40..<60).contains(tenth) { XCTAssertTrue(try call.microphone.enqueue(self.sample(tenth, .microphone))) }
            _ = await call.computer.snapshot(); _ = await call.microphone.snapshot()
        }
    }

    private func sample(_ tenth: Int, _ kind: MeetingAudioTrackKind) throws -> CMSampleBuffer {
        let frames = Self.rate / 10, start = tenth * frames, tone = Self.tones[kind] ?? 0
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(Self.rate), channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        for frame in 0..<frames { buffer.floatChannelData?[0][frame] = Float(0.3 * sin(Double(start + frame) * 2 * .pi * tone / Double(Self.rate))) }
        return try XCTUnwrap(meetingMicrophoneSynthesizeSampleBuffer(from: buffer, presentationTime: CMTime(value: Int64(start), timescale: CMTimeScale(Self.rate))))
    }

    // MARK: Checking

    private func soundFiles(in directory: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: directory.path).filter { ["mp4", "caf", "m4a"].contains(($0 as NSString).pathExtension) }.sorted()
    }

    private func assertSound(of session: MeetingSession, in directory: URL, endingAt end: ClosedRange<Double>, line: UInt = #line) throws {
        XCTAssertEqual(Set(session.audioTracks.map(\.kind)), [.microphone, .applicationAudio], line: line)
        for track in session.audioTracks {
            XCTAssertEqual(track.chunks.map(\.sequence), track.kind == .microphone ? [0, 1] : [0], line: line)
            XCTAssertEqual(track.chunks.map(\.presentationStart.seconds), track.kind == .microphone ? [0, 6] : [0], line: line)
            if track.kind == .microphone { XCTAssertEqual(track.chunks.first?.presentationEnd.seconds ?? 0, 4, accuracy: 0.000_1, line: line) }
            let last = try XCTUnwrap(track.chunks.last?.presentationEnd.seconds)
            XCTAssertTrue((end.lowerBound - 0.000_1...end.upperBound + 0.000_1).contains(last), "\(track.kind) ends at \(last)", line: line)
            for chunk in track.chunks {
                XCTAssertEqual(chunk.finalizationState, .finalized, line: line)
                let sound = chunk.storedSound, url = chunk.fileURL(relativeTo: directory)
                XCTAssertEqual(sound.measured(at: url).sha256, sound.sha256, line: line)
                let reader = try sound.open(at: url)
                let seconds = chunk.presentationEnd.seconds - chunk.presentationStart.seconds
                XCTAssertEqual(Double(reader.length) / Double(Self.rate), seconds, accuracy: 0.001, line: line)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: 16_384))
                var samples: [Float] = []
                while reader.framePosition < reader.length {
                    try reader.read(into: buffer)
                    guard buffer.frameLength > 0 else { break }
                    samples += try UnsafeBufferPointer(start: XCTUnwrap(buffer.floatChannelData?[0]), count: Int(buffer.frameLength))
                }
                XCTAssertEqual(Int64(samples.count), reader.length, line: line)
                self.assertTone(samples, rate: Double(Self.rate), of: track.kind, line: line)
            }
        }
    }

    /// Every tenth of a second holds the tone of its own source at its full height, and none of the other's.
    private func assertTone(_ samples: [Float], rate: Double, of kind: MeetingAudioTrackKind, line: UInt = #line) {
        let window = Int(rate / 10)
        for start in stride(from: window, to: samples.count - 2 * window, by: window) {
            for (other, tone) in Self.tones {
                var real = 0.0, imaginary = 0.0
                for index in 0..<window {
                    let phase = Double(index) * 2 * .pi * tone / rate
                    real += Double(samples[start + index]) * cos(phase); imaginary += Double(samples[start + index]) * sin(phase)
                }
                XCTAssertEqual(hypot(real, imaginary) / Double(window), other == kind ? 0.15 : 0, accuracy: 0.02, "\(other) at \(start)", line: line)
            }
        }
    }

    private func manifest(_ session: MeetingSession, in directory: URL) throws -> MeetingAnalysisManifest {
        let request = MeetingBackendRequest(attemptID: UUID(), session: session, sessionDirectory: directory,
                                            configuration: MeetingFinalProcessingConfiguration(languageCode: "en"))
        return try MeetingAnalysisManifestBuilder(plan: MeetingBackendPlan(request: request, descriptor: MeetingParakeetNemotronBackend.descriptor),
            observer: MeetingChunkAudioObserver(sessionDirectory: directory), analysisSampleRate: 16_000).build()
    }
}
