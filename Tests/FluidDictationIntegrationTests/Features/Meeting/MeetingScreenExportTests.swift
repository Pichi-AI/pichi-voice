#if os(macOS)
@preconcurrency import AVFoundation
import AVKit
@testable import FluidVoice_Debug
import XCTest

@MainActor
final class MeetingScreenExportTests: XCTestCase {
    private let origin = CMTime(value: 100, timescale: 1)

    private func audio(_ directory: URL, _ kind: MeetingAudioTrackKind) throws -> MeetingAudioTrack {
        let path = kind == .microphone ? "tracks/mic.caf" : "tracks/application.caf"
        let source = directory.appendingPathComponent(path)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        pcm.frameLength = 48_000
        let frequency = kind == .microphone ? 440.0 : 880.0
        let samples = try XCTUnwrap(pcm.floatChannelData?[0])
        for i in 0..<48_000 { samples[i] = Float(0.2 * sin(2 * .pi * frequency * Double(i) / 48_000)) }
        try AVAudioFile(forWriting: source, settings: format.settings).write(from: pcm)
        let size = try XCTUnwrap(source.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let chunk = MeetingAudioChunk(id: UUID(), sequence: 0, relativeFilePath: path,
                                      presentationStart: .init(value: 100, timescale: 1),
                                      presentationEnd: .init(value: 101, timescale: 1),
                                      discontinuities: [], sha256: "", byteCount: Int64(size), finalizationState: .finalized)
        return MeetingAudioTrack(id: UUID(), kind: kind, sourceIdentifier: "test", sourceDisplayName: "Synthetic",
                                 format: nil, timebase: PichiMeetingUIFixtures.timebase, health: .waiting, chunks: [chunk])
    }

    private func video(_ directory: URL) async throws {
        let encoding = MeetingVideoEncoding(size: CGSize(width: 1280, height: 720), quality: .p720)
        let writer = try MeetingWindowMovieWriter(directory: directory, origin: origin, encoding: encoding)
        var frame: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, attributes, &frame), kCVReturnSuccess)
        let pixels = try XCTUnwrap(frame)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)), 80, CVPixelBufferGetDataSize(pixels))
        CVPixelBufferUnlockBaseAddress(pixels, [])
        try writer.append(pixels, at: origin + CMTime(value: 1, timescale: 4))
        try writer.append(pixels, at: origin + CMTime(value: 3, timescale: 4))
        let status = await writer.finish(at: origin + CMTime(value: 1, timescale: 1), reason: .completed)
        XCTAssertEqual(status, .completed)
    }

    func testProfileRevocationAtPublicationRetainsOriginalsAndReleasesTemporaryExport() async throws {
        final class Admission: @unchecked Sendable {
            private let lock = NSLock()
            private var allowed = true
            func once() -> Bool { self.lock.withLock { defer { self.allowed = false }; return self.allowed } }
        }
        let dir = PichiMeetingUIFixtures.temporaryDirectory("MeetingScreenExport")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("tracks"), withIntermediateDirectories: true)
        try await video(dir)
        let input = try audio(dir, .microphone)
        let target = dir.appendingPathComponent("output.mov")
        let admission = Admission()
        do {
            _ = try await MeetingScreenExport.export(directory: dir, tracks: [input], origin: origin, destination: target,
                                                     admitted: { admission.once() })
            XCTFail("Publication must check the profile after encoding")
        } catch MeetingWindowMovie.Status.profile {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertTrue(MeetingWindowMovie.isRegular(MeetingWindowMovie.url(in: dir)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("tracks/mic.caf").path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: dir.path).contains { $0.hasPrefix(".screen-") })
    }

    func testPartialAudioRequiresRecoveryEvenWhenTheMovieCanBeExported() throws {
        let dir = PichiMeetingUIFixtures.temporaryDirectory("MeetingScreenExport")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("tracks"), withIntermediateDirectories: true)
        let screen = MeetingVideoWindow(id: 1, processID: 33, bundleID: "test", application: "Test", title: "Test",
                                        generation: UUID(), screenSelection: .window(startedMicros: 2))
        let request = MeetingScreenRecorder.Request(video: screen, sound: nil,
            microphone: .init(captureDeviceID: "input", displayName: "Test"), quality: .p720)
        var track = try audio(dir, .microphone)
        XCTAssertTrue(MeetingScreenRecorder.audioComplete([track], requested: request, loss: false))
        XCTAssertFalse(MeetingScreenRecorder.audioComplete([], requested: request, loss: false))
        XCTAssertFalse(MeetingScreenRecorder.audioComplete([track], requested: request, loss: true))
        track.chunks.append(track.chunks[0])
        track.chunks[1].finalizationState = .failed
        XCTAssertFalse(MeetingScreenRecorder.audioComplete([track], requested: request, loss: false))
        track.chunks[1].finalizationState = .finalized
        track.chunks[1].byteCount = 0
        XCTAssertFalse(MeetingScreenRecorder.audioComplete([track], requested: request, loss: false))
    }

    func testSilentOneAndTwoInputsProduceOnePortableMovie() async throws {
        let dir = PichiMeetingUIFixtures.temporaryDirectory("MeetingScreenExport")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("tracks"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await video(dir)
        let tracks = try [audio(dir, .microphone), audio(dir, .applicationAudio)]
        for count in 0...2 {
            let target = dir.appendingPathComponent("out-\(count).mov")
            let url = try await MeetingScreenExport.export(directory: dir, tracks: Array(tracks.prefix(count)),
                                                           origin: origin, destination: target)
            let asset = AVURLAsset(url: url)
            let actual = try await asset.load(.tracks)
            XCTAssertEqual(actual.filter { $0.mediaType == .audio }.count, count == 0 ? 0 : 1)
            let picture = try XCTUnwrap(actual.first { $0.mediaType == .video })
            let formats = try await picture.load(.formatDescriptions)
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(try XCTUnwrap(formats.first)), kCMVideoCodecType_HEVC)
            let duration = try await asset.load(.duration)
            XCTAssertEqual(duration.seconds, count == 0 ? 0.75 : 1.0, accuracy: 0.05)
        }
    }

    func testScreenMovieOpensPausedInMeetingDetailAndDownloadsTheOriginalSoundAndPicture() async throws {
        let dir = PichiMeetingUIFixtures.temporaryDirectory("ScreenDetail")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("tracks"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await video(dir)
        let movie = try await MeetingScreenExport.export(
            directory: dir,
            tracks: [try audio(dir, .applicationAudio)],
            origin: origin,
            destination: dir.appendingPathComponent("original.mov")
        )
        let profile = PrivateProfileStorage.current
        let session = try await MeetingScreenHistory.session(movie: movie, id: UUID(), startedAt: nil, profile: profile)
        let store = MeetingSessionStore(rootDirectory: dir.appendingPathComponent("Meetings"))
        try await store.createScreenRecording(session, movie: movie) { true }
        let history = MeetingHistorySnapshot(store: store)
        await history.refresh()
        let row = try XCTUnwrap(history.sessions.first)
        guard case let .result(detail) = MeetingTranscriptionCanvasState.history(row) else { return XCTFail("Expected a meeting detail") }
        let notes = MeetingNotesModel { _, _, _ in session }
        notes.show(detail)
        let host = PichiMeetingUIHost(
            MeetingScreenDetail(session: detail, notes: notes, onRename: nil, store: store),
            size: NSSize(width: 900, height: 760)
        )
        defer { host.close() }
        let ready = await host.settle(timeout: 4) {
            host.descendants(AVPlayerView.self).contains { $0.player?.currentItem != nil && $0.controlsStyle == .inline }
        }
        XCTAssertTrue(ready, host.dump())
        let player = try XCTUnwrap(host.descendants(AVPlayerView.self).compactMap(\.player).first)
        XCTAssertEqual(player.rate, 0)
        XCTAssertTrue(MeetingAudioReading.isActive(session.id))
        let downloaded = try await MeetingScreenHistory.download(row, into: dir, profile: profile, store: store)
        XCTAssertEqual(try Data(contentsOf: downloaded), try Data(contentsOf: movie))
        let sound = try await AVURLAsset(url: downloaded).loadTracks(withMediaType: .audio)
        XCTAssertEqual(sound.count, 1)
    }

    func testMeetingCanDownloadOnlyItsSilentVideoAfterAudioDeletion() async throws {
        let dir = PichiMeetingUIFixtures.temporaryDirectory("RetainedSilentVideo")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var session = try await MeetingWholeRecordingTests.recording(in: store)
        let saved = session
        let directory = try await store.sessionDirectory(for: session.id)
        try await self.video(directory)
        let muxed = try await MeetingScreenExport.export(
            directory: directory,
            tracks: [try self.audio(directory, .microphone)],
            origin: origin,
            destination: dir.appendingPathComponent("muxed.mov")
        )
        for index in session.audioTracks.indices { session.audioTracks[index].chunks = [] }
        session.retention.audioDeletedAt = Date()
        try await store.save(session)
        try await store.deleteAudioFiles(for: session.id)
        let playback = MeetingSegmentPlayback(store: store)
        defer { playback.stop() }
        let available = await playback.hasWindowVideo(in: session)
        XCTAssertTrue(available)
        playback.playWindowVideo(in: session, places: [])
        XCTAssertNil(playback.activeSessionID)
        let profile = PrivateProfileStorage.current
        // Even an old list row must use the newly loaded deletion state.
        let download = try await MeetingScreenHistory.download(saved, into: dir, profile: profile, store: store)
        let tracks = try await AVURLAsset(url: download).load(.tracks)
        XCTAssertEqual(tracks.map(\.mediaType), [.video])
        let file = MeetingWindowMovie.url(in: directory)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.copyItem(at: muxed, to: file)
        do {
            _ = try await MeetingScreenHistory.download(saved, into: dir, profile: profile, store: store)
            XCTFail("A substituted movie cannot restore deleted audio")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadNoPermission)
        }
        XCTAssertFalse(MeetingAudioReading.isActive(saved.id))
    }

    func testRefusesMissingVideoAndExistingDestinationWithoutRemovingSources() async throws {
        let dir = PichiMeetingUIFixtures.temporaryDirectory("ScreenExportFailure")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("tracks"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("out.mov")
        do {
            _ = try await MeetingScreenExport.export(directory: dir, tracks: [], origin: origin, destination: target)
            XCTFail("Missing picture")
        } catch { XCTAssertFalse(FileManager.default.fileExists(atPath: target.path)) }
        try await video(dir)
        let original = Data("existing file".utf8)
        try original.write(to: target)
        do {
            _ = try await MeetingScreenExport.export(directory: dir, tracks: [], origin: origin, destination: target)
            XCTFail("Existing destination")
        } catch { XCTAssertEqual(try Data(contentsOf: target), original) }
        XCTAssertTrue(MeetingWindowMovie.isRegular(MeetingWindowMovie.url(in: dir)))
    }
}
#endif
