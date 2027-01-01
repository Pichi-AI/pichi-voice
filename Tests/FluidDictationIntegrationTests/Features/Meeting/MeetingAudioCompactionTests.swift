@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import XCTest
#if os(iOS)
@testable import PichiVoiceMobile
#else
@testable import FluidVoice_Debug
#endif

/// A finished recording is kept as AAC. Real chunk writer, store, encoder and files; every file of the
/// synthetic recording is a tone of its own, so a moved or lost second is heard.
@MainActor
final class MeetingAudioCompactionTests: XCTestCase {
    private static let tones = [440.0, 660, 880]
    private static let fileSeconds = 2
    private var root = FileManager.default.temporaryDirectory
    private var suite = ""

    override func setUp() async throws {
        try await super.setUp()
        self.root = FileManager.default.temporaryDirectory.appendingPathComponent("AudioCompaction-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
        self.suite = "AudioCompaction.\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: self.suite)
        try? FileManager.default.removeItem(at: self.root)
        try await super.tearDown()
    }

    // MARK: - Sound

    func testAFinishedRecordingBecomesSmallAndKeepsEverySecondInItsPlace() async throws {
        let recording = try await self.record()
        let before = try await self.stored(recording.id)
        let sizeBefore = try self.soundBytes(recording)
        let segment = self.segment(before, from: 2.5, to: 3.5)
        let slicesBefore = try MeetingSegmentPlaybackPlan.slices(session: before, segment: segment, directory: recording.directory)
        let samplesBefore = try await self.materialized(before, in: recording.directory)
        let updatedAt = before.updatedAt
        let capturedCopy = self.root.appendingPathComponent("captured", isDirectory: true)
        try FileManager.default.copyItem(at: recording.directory, to: capturedCopy)

        await self.compact(recording)

        let after = try await self.stored(recording.id)
        let chunks = try XCTUnwrap(after.audioTracks.first?.chunks)
        XCTAssertEqual(chunks.map(\.storedRelativeFilePath), (0..<3).map { "tracks/microphone/00000\($0).m4a" })
        XCTAssertEqual(chunks.map(\.finalizationState), [.finalized, .finalized, .finalized])
        XCTAssertEqual(chunks.map(\.sha256), before.audioTracks[0].chunks.map(\.sha256), "Saved results are bound to the capture")
        XCTAssertEqual(after.updatedAt, updatedAt, "Nothing the person did has changed")
        XCTAssertEqual(try self.soundFiles(recording), (0..<3).map { "00000\($0).m4a" })
        // The fixed part of an M4A file weighs more in two seconds than in the minute of a real file.
        XCTAssertLessThan(try self.soundBytes(recording) * 4, sizeBefore)
        for chunk in chunks {
            let url = chunk.fileURL(relativeTo: recording.directory)
            XCTAssertEqual(try AVAudioFile(forReading: url).length, Int64(Self.fileSeconds * 16_000))
            let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual((mode?.int16Value ?? 0o777) & 0o077, 0, "Readable by the app only")
        }

        // Playback of a paragraph and a new transcription read the same seconds from the small files.
        let slicesAfter = try MeetingSegmentPlaybackPlan.slices(session: after, segment: segment, directory: recording.directory)
        XCTAssertEqual(slicesAfter.map(\.start), slicesBefore.map(\.start))
        XCTAssertEqual(slicesAfter.map(\.end), slicesBefore.map(\.end))
        XCTAssertEqual(slicesAfter.map(\.source.url.lastPathComponent), ["000001.m4a"])
        let samplesAfter = try await self.materialized(after, in: recording.directory)
        XCTAssertEqual(samplesAfter.count, samplesBefore.count)
        // An unfinished transcription goes on from its saved state only when its input looks the same.
        let spans = try (before: self.manifest(before, in: capturedCopy), after: self.manifest(after, in: recording.directory))
        XCTAssertEqual(spans.after.allSpans.map(\.chunk), spans.before.allSpans.map(\.chunk))
        XCTAssertEqual(spans.after.allSpans.map { span in
            var observed = span.observed
            XCTAssertNotNil(observed.compactAudio)
            observed.compactAudio = nil
            return observed
        }, spans.before.allSpans.map(\.observed))
        self.assertTones(samplesAfter)

        // The audio file for sharing.
        let shared = self.root.appendingPathComponent("shared", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false)
        let exported = try await MeetingAudioExporter.export(of: after, from: recording.directory, into: shared)
        self.assertTones(try self.samples(exported))
    }

    /// A paragraph of a saved result names the captured files, which are gone.
    func testASavedResultStillPlaysAfterItsFilesWereReplaced() async throws {
        let recording = try await self.record()
        let before = try await self.stored(recording.id)
        let manifest = try self.manifest(before, in: recording.directory)
        let backend = MeetingParakeetNemotronBackend.descriptor
        let reference = try MeetingResultSidecarStore(sessionDirectory: recording.directory).write(MeetingResultSidecar(
            backendID: backend.id, backendVersion: backend.version, attemptID: manifest.attemptID, analysisManifest: manifest,
            units: [], dispositions: [], coverageReceipts: manifest.allSpans.enumerated().map { index, span in
                MeetingSpanCoverageReceipt(id: "receipt-\(index)", spanID: span.id, analysisStart: span.analysisInterval.start,
                                           analysisEnd: span.analysisInterval.end, status: .processed)
            }
        ))
        var session = before
        session.resultSidecarReference = reference
        session.transcriptTimeDomain = .meetingRelative
        session.processingAttempts = [MeetingProcessingAttempt(
            id: manifest.attemptID, startedAt: Date(), stage: .completed, pipelineVersion: 1,
            backendID: backend.id.rawValue, backendVersion: backend.version
        )]
        try await recording.store.save(session)

        await self.compact(recording)

        let after = try await self.stored(recording.id)
        let slices = try MeetingSegmentPlaybackPlan.slices(session: after, segment: self.segment(after, from: 1.5, to: 4.5),
                                                           directory: recording.directory)
        XCTAssertEqual(slices.map(\.source.url.lastPathComponent), ["000000.m4a", "000001.m4a", "000002.m4a"])
        XCTAssertTrue(slices.allSatisfy { FileManager.default.fileExists(atPath: $0.source.url.path) })

        // The whole recording is heard through the saved result too, also without a file that is gone.
        let whole = try MeetingSegmentPlaybackPlan.wholeTrack(after.audioTracks[0].id, of: after)
        let (sound, stretches) = try await MeetingSegmentPlayback.composition(
            session: after, segment: whole, directory: recording.directory, skippingUnreadable: true
        )
        XCTAssertEqual(stretches.map(\.position), [0, 2, 4])
        self.assertTones(try self.heard(sound))
        try FileManager.default.removeItem(at: slices[1].source.url)
        let (_, rest) = try await MeetingSegmentPlayback.composition(
            session: after, segment: whole, directory: recording.directory, skippingUnreadable: true
        )
        XCTAssertEqual(rest.map(\.position), [0, 4])
    }

    /// Listening goes on from file to file. A file that is gone takes only its own seconds with it.
    func testAWholeRecordingPlaysFromFileToFile() async throws {
        let recording = try await self.record()
        for isCompact in [false, true] {
            if isCompact { await self.compact(recording) }
            let session = try await self.stored(recording.id), track = session.audioTracks[0].id
            let whole = try MeetingSegmentPlaybackPlan.wholeTrack(track, of: session)
            XCTAssertEqual(whole.end.seconds, 6, accuracy: 0.001)
            let (sound, stretches) = try await MeetingSegmentPlayback.composition(
                session: session, segment: whole, directory: recording.directory, skippingUnreadable: true
            )
            XCTAssertEqual(stretches.map(\.position), [0, 2, 4])
            XCTAssertEqual(stretches.map(\.elapsed), [0, 2, 4])
            self.assertTones(try self.heard(sound))
        }
        let session = try await self.stored(recording.id)
        try FileManager.default.removeItem(at: recording.directory.appendingPathComponent("tracks/microphone/000001.m4a"))
        let whole = try MeetingSegmentPlaybackPlan.wholeTrack(session.audioTracks[0].id, of: session)
        let (sound, stretches) = try await MeetingSegmentPlayback.composition(
            session: session, segment: whole, directory: recording.directory, skippingUnreadable: true
        )
        XCTAssertEqual(stretches.map(\.position), [0, 4])
        XCTAssertEqual(sound.duration.seconds, 4, accuracy: 0.001)
        XCTAssertEqual(MeetingSegmentPlaybackPlan.elapsed(at: 3, in: stretches), 2, "Lost seconds are passed over")
        do {
            _ = try await MeetingSegmentPlayback.composition(session: session, segment: self.segment(session, from: 2.5, to: 3.5),
                                                             directory: recording.directory, skippingUnreadable: false)
            XCTFail("A paragraph without its sound does not play")
        } catch {}
        XCTAssertThrowsError(try MeetingSegmentPlaybackPlan.wholeTrack(UUID(), of: session))
    }

    /// The lost end stays on the slider. A word in it says that it cannot be heard.
    func testTheEndOfARecordingWhoseLastFileIsGone() async throws {
        let recording = try await self.record()
        let session = try await self.stored(recording.id), track = session.audioTracks[0].id
        try FileManager.default.removeItem(at: recording.directory.appendingPathComponent("tracks/microphone/000002.caf"))
        let playback = MeetingSegmentPlayback(store: recording.store, audioSession: SilentAudio())
        defer { playback.stop() }
        let ids = [UUID(), UUID()]
        let places = [MeetingSegmentPlaybackPlan.Place(segmentID: ids[0], start: 0), .init(segmentID: ids[1], start: 4)]
        playback.play(session: session, trackID: track, places: places, from: .init(position: 1))
        await self.until { !playback.isLoading }
        XCTAssertEqual(playback.progress.duration, 6, accuracy: 0.001)
        playback.togglePause()
        playback.seek(to: 5)
        XCTAssertEqual(playback.progress.elapsed, playback.progress.duration)
        XCTAssertEqual(playback.activeSegmentID, ids[1])
        XCTAssertNil(playback.errorMessage)

        playback.play(session: session, trackID: track, places: places, from: .init(position: 4.5))
        XCTAssertNotNil(playback.errorMessage)
        XCTAssertNil(playback.activeSegmentID)
        XCTAssertFalse(playback.progress.isPlaying)
    }

    /// What the player gives out, at the rate of the recording.
    private func heard(_ sound: AVAsset) throws -> [Float] {
        let reader = try AVAssetReader(asset: sound), track = try XCTUnwrap(sound.tracks(withMediaType: .audio).first)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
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

    func testSilenceAndADamagedFileDoNotStopTheOthers() async throws {
        let recording = try await self.record(tones: [0, 660, 880])
        let damaged = recording.directory.appendingPathComponent("tracks/microphone/000001.caf")
        let handle = try FileHandle(forUpdating: damaged)
        try handle.seek(toOffset: 9_000)
        try handle.write(contentsOf: Data(repeating: 1, count: 64))
        try handle.close()

        await self.compact(recording)

        XCTAssertEqual(try self.soundFiles(recording), ["000000.m4a", "000001.caf", "000002.m4a"])
    }

    func testAQuietSecondThatIsMissingInTheCopyIsNoticed() async throws {
        let recording = try await self.record()
        let chunk = try await self.stored(recording.id).audioTracks[0].chunks[0]
        let capture = try XCTUnwrap(chunk.captureAnalysisAsset)
        func file(_ name: String, quiet: Float) throws -> URL {
            let url = self.root.appendingPathComponent(name)
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
            let output = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_000))
            buffer.frameLength = 32_000
            for frame in 0..<32_000 { buffer.floatChannelData?[0][frame] = (frame < 16_000 ? 0.3 : quiet) * sin(Float(frame) * 0.2) }
            try output.write(from: buffer)
            return url
        }
        let source = try file("source.caf", quiet: 0.005), whole = try file("whole.caf", quiet: 0.005)
        let muted = try file("muted.caf", quiet: 0)
        XCTAssertNoThrow(try MeetingAudioCompactor.compare(whole, with: source, capture: capture))
        XCTAssertThrowsError(try MeetingAudioCompactor.compare(muted, with: source, capture: capture))
    }

    // MARK: - Which recordings

    func testOnlyNewFinishedRecordingsAreCompressed() async throws {
        let session = try await self.stored(self.record().id)
        XCTAssertTrue(MeetingAudioCompaction.wants(session))
        func wants(_ change: (inout MeetingSession) -> Void) -> Bool {
            var changed = session
            change(&changed)
            return MeetingAudioCompaction.wants(changed)
        }
        XCTAssertFalse(wants { $0.retention.compactsAudio = nil }, "A recording of an earlier version stays as it is")
        XCTAssertFalse(wants { $0.retention.audioDeletedAt = Date() })
        XCTAssertFalse(wants { $0.state = .failed })
        XCTAssertFalse(wants { $0.audioTracks = [] })
        XCTAssertFalse(wants { $0.transcriptIsComplete = false; $0.endedAt = Date() }, "The rest of its text may be asked for")
        XCTAssertTrue(wants { $0.transcriptIsComplete = false; $0.endedAt = Date(timeIntervalSinceNow: -25 * 3600) })
    }

    /// The Mac: everything recorded before compact storage existed is compacted too.
    func testEarlierRecordingsAreCompressedWhereThatIsWanted() async throws {
        let recording = try await self.record(marked: false)
        let session = try await self.stored(recording.id)
        XCTAssertTrue(MeetingAudioCompaction.wants(session, includesEarlier: true))
        var deleted = session
        deleted.retention.audioDeletedAt = Date()
        XCTAssertFalse(MeetingAudioCompaction.wants(deleted, includesEarlier: true))
        let compaction = self.compaction(recording.store, includesEarlier: true)
        compaction.consider([session])
        await self.until { !compaction.isWorking }
        await compaction.forget()
        XCTAssertEqual(try self.soundFiles(recording), (0..<3).map { "00000\($0).m4a" })
        self.assertTones(try await self.materialized(self.stored(recording.id), in: recording.directory))
    }

    /// The two tracks of a call on the Mac: 48 kHz stereo, which the smaller mobile files never have.
    func testStereoSoundOfACallKeepsBothChannels() throws {
        let rate = 48_000.0, frames = AVAudioFrameCount(3 * rate)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for frame in 0..<Int(frames) {
            buffer.floatChannelData?[0][frame] = Float(0.3 * sin(Double(frame) * 2 * .pi * 440 / rate))
            buffer.floatChannelData?[1][frame] = Float(0.1 * sin(Double(frame) * 2 * .pi * 880 / rate))
        }
        let source = self.root.appendingPathComponent("call.caf")
        try autoreleasepool { try AVAudioFile(forWriting: source, settings: format.settings).write(from: buffer) }
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber).int64Value
        let capture = MeetingAudioAsset(role: .captureAnalysis, encoding: .linearPCMFloat32CAFV1, presence: .ready,
                                        relativeFilePath: "call.caf", byteCount: size,
                                        sha256: MeetingChunkPathConfinement.sha256Hex(contentsOf: source), sampleRate: rate,
                                        channelCount: 2, frameCount: Int64(frames))
        let copy = try MeetingAudioCompactor.encode(capture, in: self.root)
        XCTAssertEqual(copy.channelCount, 2)
        XCTAssertEqual(copy.frameCount, Int64(frames))
        XCTAssertLessThan(copy.byteCount * 15, size)
        let file = try AVAudioFile(forReading: self.root.appendingPathComponent(copy.relativeFilePath))
        let read = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        try file.read(into: read)
        func level(_ channel: Int) -> Float {
            (24_000..<72_000).map { abs(read.floatChannelData?[channel][$0] ?? 0) }.max() ?? 0
        }
        XCTAssertEqual(level(0), 0.3, accuracy: 0.03)
        XCTAssertEqual(level(1), 0.1, accuracy: 0.03)

        // Across both channels the missing voice costs only 10% of the energy, below the 25% limit.
        let missing = self.root.appendingPathComponent("missing-right.caf")
        let channels = try XCTUnwrap(buffer.floatChannelData)
        channels[1].update(repeating: 0, count: Int(frames))
        try autoreleasepool { try AVAudioFile(forWriting: missing, settings: format.settings).write(from: buffer) }
        XCTAssertThrowsError(try MeetingAudioCompactor.compare(missing, with: source, capture: capture)) { error in
            guard case MeetingAudioCompactorError.copyDiffers = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testARecordingWithoutTheMarkKeepsItsFiles() async throws {
        let recording = try await self.record(marked: false)
        let files = try self.contents(recording)
        await self.compact(recording)
        XCTAssertEqual(try self.contents(recording), files)
    }

    // MARK: - Interruption at any point

    func testStoppingAfterTheCopiesLosesNothingAndTheNextRunFinishes() async throws {
        let recording = try await self.record()
        let session = try await self.stored(recording.id)
        // The app ends after the copies were recorded beside the sound, before the recording was saved.
        _ = try await MeetingAudioCompactor.makeCopies(of: session, in: recording.directory) { _ in }
        XCTAssertEqual(try self.soundFiles(recording).count, 6)

        let relaunched = MeetingSessionStore(rootDirectory: self.root)
        let opened = try await relaunched.load(id: recording.id)
        XCTAssertEqual(opened?.audioTracks.first?.chunks.map(\.finalizationState), [.finalized, .finalized, .finalized])
        self.assertTones(try await self.materialized(XCTUnwrap(opened), in: recording.directory))

        await self.compact(recording, store: relaunched)
        XCTAssertEqual(try self.soundFiles(recording), (0..<3).map { "00000\($0).m4a" })
    }

    func testABrokenCopyGivesWayToTheCaptureWhileThatIsStillThere() async throws {
        let recording = try await self.record()
        let session = try await self.stored(recording.id)
        let copies = try await MeetingAudioCompactor.makeCopies(of: session, in: recording.directory) { _ in }
        _ = try await recording.store.keepCompactAudio(copies, for: recording.id, expectedOwnership: nil)
        try Data("broken".utf8).write(to: recording.directory.appendingPathComponent("tracks/microphone/000001.m4a"))

        let opened = try await self.stored(recording.id)
        XCTAssertEqual(opened.audioTracks[0].chunks.map { ($0.storedRelativeFilePath as NSString).pathExtension }, ["m4a", "caf", "m4a"])
        XCTAssertEqual(opened.audioTracks[0].chunks.map(\.finalizationState), [.finalized, .finalized, .finalized])

        try FileManager.default.removeItem(at: recording.directory.appendingPathComponent("tracks/microphone/000001.caf"))
        let lost = try await self.stored(recording.id)
        XCTAssertEqual(lost.audioTracks[0].chunks.map(\.finalizationState), [.finalized, .failed, .finalized], "Lost sound is never called complete")
    }

    func testACopyThatWentBadBeforeTheCaptureWasRemovedIsMadeAgain() async throws {
        let recording = try await self.record()
        let session = try await self.stored(recording.id)
        let copies = try await MeetingAudioCompactor.makeCopies(of: session, in: recording.directory) { _ in }
        _ = try await recording.store.keepCompactAudio(copies, for: recording.id, expectedOwnership: nil)
        let copy = recording.directory.appendingPathComponent("tracks/microphone/000001.m4a")
        var bytes = try Data(contentsOf: copy)
        bytes.replaceSubrange(2_000..<2_064, with: Data(repeating: 0, count: 64))
        try bytes.write(to: copy)

        await self.compact(recording)

        XCTAssertEqual(try self.soundFiles(recording), (0..<3).map { "00000\($0).m4a" })
        self.assertTones(try await self.materialized(self.stored(recording.id), in: recording.directory))
    }

    /// A save that began with the state from before names files that are gone.
    func testALateSaveOfTheOldStateDoesNotLoseTheSound() async throws {
        let recording = try await self.record()
        let old = try await self.stored(recording.id)
        await self.compact(recording)
        try await recording.store.save(old)

        let opened = try await self.stored(recording.id)
        XCTAssertEqual(opened.audioTracks[0].chunks.map(\.finalizationState), [.finalized, .finalized, .finalized])
        self.assertTones(try await self.materialized(opened, in: recording.directory))
        await self.compact(recording)
        let raw = try await recording.store.loadTranscript(id: recording.id)
        XCTAssertEqual(raw?.audioTracks[0].chunks.map(\.storedRelativeFilePath), (0..<3).map { "tracks/microphone/00000\($0).m4a" })
    }

    /// The same store: the title was read before the sound became compact and is saved after the old files are gone.
    func testATitleSavedLateKeepsTheNewPlacesOfTheSound() async throws {
        let recording = try await self.record()
        let read = try await recording.store.loadTranscript(id: recording.id)
        var old = try XCTUnwrap(read)
        await self.compact(recording)
        old.title = "A new title"
        try await recording.store.save(old)

        let raw = try await recording.store.loadTranscript(id: recording.id)
        XCTAssertEqual(raw?.title, "A new title")
        XCTAssertEqual(raw?.audioTracks[0].chunks.map(\.storedRelativeFilePath), (0..<3).map { "tracks/microphone/00000\($0).m4a" })
        XCTAssertEqual(try self.soundFiles(recording), (0..<3).map { "00000\($0).m4a" }, "No second copy stays behind")

        // Sound that the person deletes afterwards does not come back with a late save.
        try await recording.store.deleteAudioFiles(for: recording.id)
        old.retention.audioDeletedAt = Date()
        try await recording.store.save(old)
        let silent = try await recording.store.loadTranscript(id: recording.id)
        XCTAssertNil(silent?.audioTracks[0].chunks.first?.compactAudio)
    }

    func testLateEditsKeepCompactAudioAfterOtherMigrationsAndRelaunch() async throws {
        let first = try await self.record()
        let read = try await first.store.loadTranscript(id: first.id)
        var stale = try XCTUnwrap(read)
        let otherReader = MeetingSessionStore(rootDirectory: self.root, keepsTranscripts: true)
        _ = try await otherReader.loadTranscript(id: first.id)
        await self.compact(first)
        let paths = (0..<3).map { "tracks/microphone/00000\($0).m4a" }
        for _ in 0..<4 {
            let next = try await self.record(tones: [440])
            await self.compact(next, store: first.store)
            XCTAssertEqual(try self.soundFiles(next), ["000000.m4a"])
        }

        // Check the stored metadata directly. A full audio load could repair a stale
        // manifest from the ledger and hide the regression.
        let fresh = MeetingSessionStore(rootDirectory: self.root)
        for (index, writer) in [first.store, otherReader, fresh].enumerated() {
            stale.title = "Late edit \(index)"
            try await writer.save(stale)
            let saved = try await MeetingSessionStore(rootDirectory: self.root).loadTranscript(id: first.id)
            let edited = try XCTUnwrap(saved)
            XCTAssertEqual(edited.title, stale.title)
            XCTAssertEqual(edited.audioTracks[0].chunks.map(\.storedRelativeFilePath), paths)
            XCTAssertEqual(edited.audioTracks[0].chunks.map(\.sha256), stale.audioTracks[0].chunks.map(\.sha256))
            self.assertTones(try await self.materialized(edited, in: first.directory))
        }
    }

    func testLateEditCannotUndoAudioDeletionOrRecreateADeletedCompactRecording() async throws {
        let recording = try await self.record(tones: [660])
        let before = try await self.stored(recording.id)
        await self.compact(recording)
        let read = try await recording.store.loadTranscript(id: recording.id)
        let after = try XCTUnwrap(read)
        XCTAssertNotNil(after.audioTracks[0].chunks.first?.compactAudio)

        // First simulate the interval after the manifest was cleared but before tracks were removed.
        var deleted = after
        let when = Date(timeIntervalSince1970: 1_780_000_000)
        deleted.retention.audioDeletedAt = when
        deleted.audioTracks[0].chunks = []
        try await recording.store.save(deleted)
        for (index, snapshot) in [before, after].enumerated() {
            var stale = snapshot
            stale.title = "Still editable \(index)"
            let writer = MeetingSessionStore(rootDirectory: self.root)
            try await writer.save(stale)
            let saved = try await recording.store.loadTranscript(id: recording.id)
            XCTAssertEqual(saved?.title, stale.title)
            XCTAssertEqual(saved?.retention.audioDeletedAt, when)
            XCTAssertEqual(saved?.audioTracks[0].chunks, [])
            try await recording.store.deleteAudioFiles(for: recording.id)
        }
        try await recording.store.delete(id: recording.id)
        do {
            try await MeetingSessionStore(rootDirectory: self.root).save(before)
            XCTFail("A late edit must not recreate a deleted recording after restarting")
        } catch MeetingSessionStoreError.sessionDeleted {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.directory.path))
    }

    func testLateEditReusesListedAudioButObservesExternalDeletion() async throws {
        let recording = try await self.record(tones: [440])
        var edit = try await self.stored(recording.id)
        await self.compact(recording)
        let writer = MeetingSessionStore(rootDirectory: self.root)
        let rows = try await writer.loadHistoryList()
        let copy = try XCTUnwrap(rows.first?.audioTracks.first?.chunks.first?.compactAudio)
        #if DEBUG
        let before = await writer.parsedFilesForTesting.count
        #endif
        edit.title = "New title"
        try await writer.save(edit)
        #if DEBUG
        let reads = await writer.parsedFilesForTesting.dropFirst(before)
        XCTAssertFalse(reads.contains(edit.id.uuidString), "A verified list row has the full compact audio metadata")
        #endif
        let written = try await writer.loadHistoryList()
        XCTAssertEqual(written.first?.audioTracks.first?.chunks.first?.compactAudio, copy)
        var removed = try await self.stored(recording.id)
        removed.retention.audioDeletedAt = Date(timeIntervalSince1970: 1_780_000_000)
        removed.audioTracks[0].chunks = []
        try await recording.store.save(removed)
        edit.title = "Later edit"
        try await writer.save(edit)
        let saved = try await self.stored(recording.id)
        XCTAssertEqual(saved.title, edit.title)
        XCTAssertEqual(saved.retention.audioDeletedAt, removed.retention.audioDeletedAt)
        XCTAssertTrue(saved.audioTracks[0].chunks.isEmpty)
    }

    func testCompactEditsStayWithTheirOwnerAndLiveCheckpointsSkipTheLookup() async throws {
        let recording = try await self.record(tones: [440])
        let before = try await self.stored(recording.id)
        let writer = MeetingSessionStore(rootDirectory: self.root)
        var live = before
        live.state = .recording
        live.endedAt = nil
        for _ in 0..<3 { try await writer.save(live) }
        #if DEBUG
        let decoded = await writer.parsedFilesForTesting
        XCTAssertFalse(decoded.contains(before.id.uuidString))
        #endif
        try await writer.save(before)
        await self.compact(recording)

        var foreign = before
        foreign.profileOwnership = .init(
            profileID: "foreign",
            issuer: "synthetic",
            subject: "other",
            internalUserID: nil,
            organizationID: nil,
            workspaceID: nil
        )
        foreign.title = "Another profile"
        do {
            try await writer.save(foreign)
            XCTFail("A compact copy cannot be carried between owners")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteNoPermission)
        }
        let saved = try await writer.loadTranscript(id: recording.id)
        XCTAssertEqual(saved?.title, before.title)
        XCTAssertNotNil(saved?.audioTracks[0].chunks.first?.compactAudio)
    }

    func testEmptyInterruptedCheckpointCanStartButCannotUndoDismissalOrDeletion() async throws {
        let store = MeetingSessionStore(rootDirectory: self.root)
        var first = MeetingSession(
            configuration: Self.configuration,
            startedAt: Date(timeIntervalSince1970: 1_780_000_000),
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
        first.state = .interrupted
        first.endedAt = first.startedAt.addingTimeInterval(1)
        first.audioTracks = [Self.track(first.timebase)]
        try await store.save(first)
        let saved = try await store.loadTranscript(id: first.id)
        XCTAssertEqual(saved?.state, .interrupted)
        XCTAssertEqual(saved?.audioTracks, first.audioTracks)

        var dismissed = first
        dismissed.recoveryResolvedAt = first.startedAt.addingTimeInterval(2)
        try await store.save(dismissed)
        try await MeetingSessionStore(rootDirectory: self.root).save(first)
        let edited = try await store.loadTranscript(id: first.id)
        XCTAssertEqual(edited?.recoveryResolvedAt, dismissed.recoveryResolvedAt)

        var cleared = first
        cleared.retention.audioDeletedAt = first.startedAt.addingTimeInterval(3)
        try await store.save(cleared)
        try await MeetingSessionStore(rootDirectory: self.root).save(first)
        let deleted = try await store.loadTranscript(id: first.id)
        XCTAssertEqual(deleted?.retention.audioDeletedAt, cleared.retention.audioDeletedAt)
        XCTAssertEqual(deleted?.recoveryResolvedAt, dismissed.recoveryResolvedAt)
        try await store.delete(id: first.id)
        for stale in [dismissed, cleared] {
            do {
                try await MeetingSessionStore(rootDirectory: self.root).save(stale)
                XCTFail("Only an initial interruption may start without sound")
            } catch MeetingSessionStoreError.sessionDeleted {}
        }
    }

    func testFirstSaveAfterTheWriterWorksForBothFormatsAndRequiresTheActualSound() async throws {
        for encoding in [MeetingAudioEncoding.linearPCMFloat32CAFV1, .aacLCRecordingV1] {
            let (store, directory, session) = try await self.finishedWithoutManifest(encoding)
            let manifest = directory.appendingPathComponent("session.json")
            XCTAssertFalse(FileManager.default.fileExists(atPath: manifest.path))
            var changed = session
            let wrongDigest = String(repeating: "0", count: 64)
            changed.audioTracks[0].chunks[0].sha256 = wrongDigest
            changed.audioTracks[0].chunks[0].captureAnalysisAsset?.sha256 = wrongDigest
            do {
                try await store.save(changed)
                XCTFail("A stale hash cannot establish ownership of a first recording")
            } catch MeetingSessionStoreError.sessionDeleted {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: manifest.path))

            try await store.save(session)
            let saved = try await MeetingSessionStore(rootDirectory: self.root).loadTranscript(id: session.id)
            XCTAssertEqual(saved?.audioTracks.first?.chunks, session.audioTracks.first?.chunks)
            XCTAssertTrue(FileManager.default.fileExists(atPath: manifest.path))
        }
    }

    func testLateAACAndEmptySnapshotsCannotReverseAudioDeletion() async throws {
        let (store, directory, session) = try await self.finishedWithoutManifest(.aacLCRecordingV1)
        try await store.save(session)
        var cleared = session
        cleared.audioTracks[0].chunks = []
        let deletedAt = Date(timeIntervalSince1970: 1_780_000_000)
        cleared.retention.audioDeletedAt = deletedAt
        try await store.save(cleared)
        for withFiles in [true, false] {
            if !withFiles { try await store.deleteAudioFiles(for: session.id) }
            for withChunks in [true, false] {
                var stale = session
                if !withChunks { stale.audioTracks[0].chunks = [] }
                stale.title = "Late edit \(withFiles) \(withChunks)"
                try await MeetingSessionStore(rootDirectory: self.root).save(stale)
                let saved = try await store.loadTranscript(id: session.id)
                XCTAssertEqual(saved?.title, stale.title)
                XCTAssertEqual(saved?.retention.audioDeletedAt, deletedAt)
                XCTAssertEqual(saved?.audioTracks.first?.chunks, [])
            }
        }
        try await store.delete(id: session.id)
        for stale in [session, cleared] {
            do {
                try await MeetingSessionStore(rootDirectory: self.root).save(stale)
                XCTFail("No retained snapshot should recreate the folder of a deleted recording")
            } catch MeetingSessionStoreError.sessionDeleted {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testLateRecoveryEditsCannotUndoTheRemovalOfAnInterruptedRecording() async throws {
        for state in [MeetingSessionState.interrupted, .failed] {
            let (store, directory, source) = try await self.finishedWithoutManifest(.aacLCRecordingV1)
            var offer = source
            offer.state = state
            offer.transcriptIsComplete = false
            try await store.save(offer)
            var dismissed = offer
            dismissed.recoveryResolvedAt = Date(timeIntervalSince1970: 1_780_000_000)
            try await store.save(dismissed)
            var earlier = offer
            earlier.title = "Edited before expiry"
            try await MeetingSessionStore(rootDirectory: self.root).save(earlier)
            let stored = try await store.loadTranscript(id: offer.id)
            XCTAssertEqual(stored?.recoveryResolvedAt, dismissed.recoveryResolvedAt)
            XCTAssertTrue(stored?.hasFinalizedAudio == true)
            XCTAssertNil(stored?.retention.audioDeletedAt)
            var cleared = dismissed
            let deletion = Date(timeIntervalSince1970: 1_780_000_100)
            cleared.retention.audioDeletedAt = deletion
            cleared.audioTracks[0].chunks = []
            try await store.save(cleared)
            try await store.deleteAudioFiles(for: offer.id)
            for var stale in [dismissed, offer] {
                stale.title = "Preserved offline edit"
                try await MeetingSessionStore(rootDirectory: self.root).save(stale)
                let reopened = try await store.loadTranscript(id: offer.id)
                XCTAssertEqual(reopened?.title, stale.title)
                XCTAssertEqual(reopened?.retention.audioDeletedAt, deletion)
                XCTAssertEqual(reopened?.recoveryResolvedAt, dismissed.recoveryResolvedAt)
                XCTAssertFalse(try XCTUnwrap(reopened).hasFinalizedAudio)
            }
            try await store.delete(id: offer.id)
            for stale in [offer, dismissed] {
                do {
                    try await MeetingSessionStore(rootDirectory: self.root).save(stale)
                    XCTFail("Editing an old offer cannot recreate a deleted recording")
                } catch MeetingSessionStoreError.sessionDeleted {}
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }
    }

    func testInterruptedRetryDoesNotInheritDismissalIfItsFirstCheckpointWasLost() async throws {
        let (store, _, source) = try await self.finishedWithoutManifest(.aacLCRecordingV1)
        var interrupted = source
        interrupted.state = .interrupted
        interrupted.transcriptIsComplete = false
        interrupted.recoveryResolvedAt = source.startedAt.addingTimeInterval(3)
        try await store.save(interrupted)

        var retry = interrupted
        retry.recoveryResolvedAt = nil
        retry.processingAttempts.append(.init(
            id: UUID(),
            startedAt: source.startedAt.addingTimeInterval(4),
            completedAt: source.startedAt.addingTimeInterval(5),
            stage: .pending,
            pipelineVersion: 1,
            errorCode: "interrupted"
        ))
        // No .processing save reached the store before this attempt was interrupted.
        try await MeetingSessionStore(rootDirectory: self.root).save(retry)
        var oldEdit = interrupted
        oldEdit.recoveryResolvedAt = nil
        oldEdit.title = "Previous attempt"
        do {
            try await store.save(oldEdit)
            XCTFail("Identical dismissal flags must not let an old edit replace a newer retry")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .ESTALE)
        }
        let newest = try await store.loadTranscript(id: source.id)
        XCTAssertEqual(newest?.processingAttempts.last?.id, retry.processingAttempts.last?.id)
        XCTAssertEqual(newest?.title, retry.title)
        do {
            try await store.save(interrupted)
            XCTFail("An older dismissal cannot make the retry eligible for audio deletion")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .ESTALE)
        }
        let offers = try await store.loadRecoverable()
        XCTAssertEqual(offers.map(\.id), [retry.id])
        XCTAssertNil(offers.first?.recoveryResolvedAt)
        XCTAssertEqual(offers.first?.processingAttempts.last?.id, retry.processingAttempts.last?.id)

        var dismissed = retry
        dismissed.recoveryResolvedAt = source.startedAt.addingTimeInterval(6)
        try await store.save(dismissed)
        interrupted.recoveryResolvedAt = nil
        do {
            try await store.save(interrupted)
            XCTFail("An edit before the retry cannot reopen its dismissed offer")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .ESTALE)
        }
        try await MeetingSessionStore(rootDirectory: self.root).save(retry)
        let afterEdit = try await store.loadRecoverable()
        XCTAssertTrue(afterEdit.isEmpty)
    }

    func testCompletedSaveRefusesUnreadableOrForeignAudioMetadata() async throws {
        let (store, directory, session) = try await self.finishedWithoutManifest(.aacLCRecordingV1)
        try await store.save(session)
        let manifest = directory.appendingPathComponent("session.json")
        let original = try Data(contentsOf: manifest)
        var stale = session
        stale.audioTracks[0].chunks = []
        stale.profileOwnership = .init(
            profileID: "foreign",
            issuer: "synthetic",
            subject: "other",
            internalUserID: nil,
            organizationID: nil,
            workspaceID: nil
        )
        do {
            try await store.save(stale)
            XCTFail("An empty snapshot cannot change the owner")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteNoPermission)
        }
        XCTAssertEqual(try Data(contentsOf: manifest), original)

        let damaged = Data("unreadable synthetic manifest".utf8)
        try damaged.write(to: manifest, options: .atomic)
        do {
            try await store.save(session)
            XCTFail("An unreadable deletion marker cannot be replaced by an old recording")
        } catch is DecodingError {}
        XCTAssertEqual(try Data(contentsOf: manifest), damaged)
    }

    // MARK: - Beside other work

    func testARecordingThatStartsWhileTheWorkReadsItsFilesStopsItBeforeTheFirstCopy() async throws {
        let recording = try await self.record()
        var asked = 0
        let compaction = self.compaction(recording.store, isAllowed: { asked += 1; return asked == 1 })
        try await compaction.consider([self.stored(recording.id)])
        await self.until { asked > 3 }
        XCTAssertEqual(try self.soundFiles(recording), (0..<3).map { "00000\($0).caf" })
        await compaction.forget()
    }

    func testARecordingBeingPlayedDoesNotHoldUpTheOthers() async throws {
        let played = try await self.record(), other = try await self.record()
        let reading = MeetingAudioReading(played.id)
        let compaction = self.compaction(played.store)
        try await compaction.consider([self.stored(played.id), self.stored(other.id)])
        await self.until { (try? self.soundFiles(other)) == (0..<3).map { "00000\($0).m4a" } }
        await self.until { (try? self.soundFiles(played).count) == 6 }
        withExtendedLifetime(reading) {}
        await compaction.forget()
    }

    func testAReaderKeepsTheCapturedFilesUntilItIsDone() async throws {
        let recording = try await self.record()
        var reading: MeetingAudioReading? = MeetingAudioReading(recording.id)
        let compaction = self.compaction(recording.store)
        try await compaction.consider([self.stored(recording.id)])
        await self.until { (try? self.soundFiles(recording).count) == 6 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(try self.soundFiles(recording).count, 6, "The player still has the old names")

        XCTAssertNotNil(reading)
        reading = nil
        await self.until { (try? self.soundFiles(recording).count) == 3 }
        XCTAssertEqual(try self.soundFiles(recording), (0..<3).map { "00000\($0).m4a" })
        await compaction.forget()
    }

    func testARecordingThatStartsHoldsTheWorkAndItGoesOnAfterwards() async throws {
        let recording = try await self.record()
        let gate = Gate()
        gate.isOpen = false
        let compaction = self.compaction(recording.store, isAllowed: { gate.isOpen })
        try await compaction.consider([self.stored(recording.id)])
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(try self.soundFiles(recording), (0..<3).map { "00000\($0).caf" })

        gate.isOpen = true
        await self.until { (try? self.soundFiles(recording).contains("000000.m4a")) == true }
        gate.isOpen = false
        compaction.interrupt()
        try await Task.sleep(for: .milliseconds(100))
        let stopped = try self.soundFiles(recording)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(try self.soundFiles(recording), stopped, "Nothing is compressed beside a recording")
        XCTAssertLessThan(stopped.count, 6)
        let opened = try await self.stored(recording.id)
        self.assertTones(try await self.materialized(opened, in: recording.directory))

        gate.isOpen = true
        await self.until { (try? self.soundFiles(recording)) == (0..<3).map { "00000\($0).m4a" } }
        await compaction.forget()
    }

    func testDeletingARecordingLeavesNoFileBehind() async throws {
        let recording = try await self.record()
        let compaction = self.compaction(recording.store)
        try await compaction.consider([self.stored(recording.id)])
        await self.until { (try? self.soundFiles(recording).contains { $0.hasSuffix(".m4a") }) == true }
        await compaction.remove(recording.id)
        try await recording.store.delete(id: recording.id)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.directory.path))
    }

    // MARK: - The whole way of a recording

    func testARecordingIsCompressedAfterItsTranscriptAndCanBeDeleted() async throws {
        let settings = try SettingsStore(defaults: XCTUnwrap(UserDefaults(suiteName: self.suite)))
        settings.meetingAudioRetentionPolicy = .never
        settings.meetingLocationEnabled = false
        let store = MeetingSessionStore(rootDirectory: self.root)
        let capture = Capture()
        // Use the injected processing owner for live input as well as the final transcript.
        // The separate caption worker can install a model into the first-use tests' container.
        let processing = Processing()
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: processing, audioArbiter: Arbiter(), settings: settings,
            registeredModelsExistOnDisk: { _ in true }, keepsNewAudioCompact: true
        )
        var configuration = Self.configuration
        configuration.speakerProcessingMode = .streaming
        configuration.speakerLabelsEnabled = false
        let started = try await coordinator.startRecording(configuration: configuration)
        XCTAssertEqual(processing.preparedSession, started.id)
        XCTAssertEqual(started.retention.compactsAudio, true)
        let directory = try await store.sessionDirectory(for: started.id)
        _ = try await coordinator.stopAndTranscribe()
        let recording = Recording(store: store, id: started.id, directory: directory)

        await self.until(seconds: 20) { (try? self.soundFiles(recording)) == (0..<3).map { "00000\($0).m4a" } }
        XCTAssertEqual(try self.soundFiles(recording), (0..<3).map { "00000\($0).m4a" })
        let saved = try await self.stored(started.id)
        XCTAssertEqual(saved.transcriptSegments.map(\.text), ["synthetic words"])
        XCTAssertEqual(coordinator.latestCompletedSession?.audioTracks.first?.chunks.map(\.storedRelativeFilePath),
                       saved.audioTracks.first?.chunks.map(\.storedRelativeFilePath), "The open page plays the files that exist")

        try await coordinator.deleteAudio(sessionID: started.id)
        XCTAssertEqual(try self.soundFiles(recording), [])
        await coordinator.shutdownForTermination()
    }

    func testACoordinatorWithoutCompactStorageLeavesTheSoundAlone() async throws {
        let settings = try SettingsStore(defaults: XCTUnwrap(UserDefaults(suiteName: self.suite)))
        settings.meetingAudioRetentionPolicy = .never
        let recording = try await self.record()
        let files = try self.contents(recording)
        let coordinator = MeetingSessionCoordinator(store: recording.store, capture: Capture(), processing: Processing(),
                                                    audioArbiter: Arbiter(), settings: settings, keepsNewAudioCompact: false)
        await coordinator.sweepExpiredAudio()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(try self.contents(recording), files)
        await coordinator.shutdownForTermination()
    }

    /// As the Mac app makes its coordinator: earlier recordings too, and only with power for it.
    func testACoordinatorCompressesEarlierRecordingsOnlyWithPower() async throws {
        let settings = try SettingsStore(defaults: XCTUnwrap(UserDefaults(suiteName: self.suite)))
        settings.meetingAudioRetentionPolicy = .never
        settings.meetingLocationEnabled = false
        let recording = try await self.record(marked: false)
        let files = try self.soundFiles(recording)
        for hasPower in [false, true] {
            let coordinator = MeetingSessionCoordinator(store: recording.store, capture: Capture(), processing: Processing(), audioArbiter: Arbiter(),
                                                        settings: settings, keepsNewAudioCompact: true, compactsEarlierAudio: true,
                                                        hasPowerForCompaction: { hasPower })
            await coordinator.sweepExpiredAudio()
            if hasPower {
                await self.until(seconds: 20) { (try? self.soundFiles(recording)) == (0..<3).map { "00000\($0).m4a" } }
            } else {
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(try self.soundFiles(recording), files)
            }
            await coordinator.shutdownForTermination()
        }
        self.assertTones(try await self.materialized(self.stored(recording.id), in: recording.directory))
    }

    func testAnHourOnAPhoneNeedsAboutAGigabyteFree() {
        let hour = MeetingPCMStoragePolicy.requiredFreeBytesForMobileCapture(duration: 3600)
        XCTAssertGreaterThan(hour, 2 * 3600 * 16_000 * 4, "The sound and its working copy fit")
        XCTAssertLessThan(hour, 1_200_000_000)
        XCTAssertLessThan(hour, MeetingPCMStoragePolicy.requiredFreeBytes(trackCount: 1))
        XCTAssertGreaterThan(MeetingPCMStoragePolicy.requiredFreeBytesForMobileCapture(duration: 7200), hour)
        XCTAssertGreaterThan(MeetingPCMStoragePolicy.requiredFreeBytesForMobileCapture(duration: .nan), 0)
    }

    // MARK: - Recording

    private struct Recording {
        let store: MeetingSessionStore
        let id: MeetingSessionID
        let directory: URL
    }

    private final class Gate { var isOpen = true }

    fileprivate static let configuration = MeetingCaptureConfiguration(
        mode: .inRoom, title: "Synthetic", microphone: MeetingMicrophoneIdentity(captureDeviceID: "synthetic", displayName: "Synthetic"))

    fileprivate static func track(_ timebase: MeetingTimebaseMetadata) -> MeetingAudioTrack {
        MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic", format: nil,
                          timebase: timebase, health: .waiting, chunks: [])
    }

    private func finishedWithoutManifest(_ encoding: MeetingAudioEncoding) async throws -> (MeetingSessionStore, URL, MeetingSession) {
        let store = MeetingSessionStore(rootDirectory: self.root)
        var session = MeetingSession(
            configuration: Self.configuration,
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
        let directory = try await store.sessionDirectory(for: session.id)
        let track = Self.track(session.timebase)
        if encoding == .linearPCMFloat32CAFV1 {
            session.audioTracks = try await [Self.write(track, into: directory, tones: [440])]
        } else {
            let writer = try MeetingAudioChunkWriter(track: track, sessionDirectory: directory, chunkDuration: 60, eventHandler: { _ in })
            for packet in 0..<20 {
                XCTAssertTrue(writer.enqueue(try Self.sample(from: packet * 1_600, tone: 440)))
                _ = await writer.snapshot()
            }
            session.audioTracks = [await writer.stop()]
        }
        let first = try XCTUnwrap(session.audioTracks.first?.chunks.first)
        XCTAssertEqual(first.captureAnalysisAsset?.encoding, encoding)
        XCTAssertEqual(first.finalizationState, .finalized)
        session.state = .completed
        session.endedAt = session.startedAt.addingTimeInterval(2)
        session.transcriptIsComplete = true
        return (store, directory, session)
    }

    private func record(tones: [Double] = MeetingAudioCompactionTests.tones, marked: Bool = true) async throws -> Recording {
        let store = MeetingSessionStore(rootDirectory: self.root)
        var session = MeetingSession(configuration: Self.configuration, startedAt: Date(timeIntervalSinceNow: -3600), timebase:
            MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        session.audioTracks = [Self.track(session.timebase)]
        session.state = .recording
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        session.audioTracks = try await [Self.write(session.audioTracks[0], into: directory, tones: tones)]
        session.state = .completed
        session.endedAt = session.startedAt.addingTimeInterval(6)
        session.transcriptIsComplete = true
        if marked { session.retention.compactsAudio = true }
        try await store.save(session)
        return Recording(store: store, id: session.id, directory: directory)
    }

    /// One closed file for every tone.
    fileprivate static func write(_ track: MeetingAudioTrack, into directory: URL, tones: [Double] = MeetingAudioCompactionTests.tones) async throws
        -> MeetingAudioTrack {
        let writer = try MeetingAudioChunkWriter.withAFileForEachChunk(in: directory) {
            try MeetingAudioChunkWriter(track: track, sessionDirectory: directory, chunkDuration: 60, eventHandler: { _ in })
        }
        for (file, tone) in tones.enumerated() {
            for packet in 0..<(self.fileSeconds * 10) {
                let start = (file * self.fileSeconds * 10 + packet) * 1_600
                _ = try writer.enqueue(self.sample(from: start, tone: tone))
                _ = await writer.snapshot()
            }
            // Closes this file; the next packet follows without a gap in the next one.
            _ = await writer.beginSplice()
        }
        return await writer.stop()
    }

    private static func sample(from start: Int, tone: Double) throws -> CMSampleBuffer {
        let frames = 1_600, rate = 16_000.0
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: true))
        let bytes = (0..<frames).map { Float(0.3 * sin(Double(start + $0) * 2 * .pi * tone / rate)) }.withUnsafeBytes { Data($0) }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count,
                                           blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                           dataLength: bytes.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        let buffer = try XCTUnwrap(block)
        bytes.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                CMBlockBufferReplaceDataBytes(with: base, blockBuffer: buffer, offsetIntoDestination: 0, dataLength: bytes.count)
            }
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 16_000),
                                        presentationTimeStamp: CMTime(value: Int64(start), timescale: 16_000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: buffer, formatDescription: format.formatDescription,
                                  sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
                                  sampleSizeArray: nil, sampleBufferOut: &sample)
        return try XCTUnwrap(sample)
    }

    // MARK: - Checking

    private func compaction(_ store: MeetingSessionStore, isAllowed: @escaping @MainActor () -> Bool = { true },
                            includesEarlier: Bool = false) -> MeetingAudioCompaction {
        MeetingAudioCompaction(store: store, isAllowed: isAllowed, isFree: { _ in true }, saved: { _ in },
                               rest: { _ in try await Task.sleep(for: .milliseconds(20)) }, retryDelay: .milliseconds(20),
                               includesEarlier: includesEarlier)
    }

    /// Runs until the work has nothing left to do.
    private func compact(_ recording: Recording, store: MeetingSessionStore? = nil) async {
        let compaction = self.compaction(store ?? recording.store)
        guard let session = try? await self.stored(recording.id) else { return XCTFail("No recording") }
        compaction.consider([session])
        await self.until { !compaction.isWorking }
        await compaction.forget()
    }

    private func stored(_ id: MeetingSessionID) async throws -> MeetingSession {
        let session = try await MeetingSessionStore(rootDirectory: self.root).load(id: id)
        return try XCTUnwrap(session)
    }

    private func until(seconds: TimeInterval = 10, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out", file: file, line: line) }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func soundFiles(_ recording: Recording) throws -> [String] {
        let folder = recording.directory.appendingPathComponent("tracks/microphone")
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".caf") || ($0.hasSuffix(".m4a") && !$0.contains("tmp")) }.sorted()
    }

    private func soundBytes(_ recording: Recording) throws -> Int {
        try self.contents(recording).values.reduce(0) { $0 + $1.count }
    }

    private func contents(_ recording: Recording) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: self.soundFiles(recording).map { name in
            (name, try Data(contentsOf: recording.directory.appendingPathComponent("tracks/microphone/\(name)")))
        })
    }

    private func segment(_ session: MeetingSession, from start: Double, to end: Double) -> MeetingTranscriptSegment {
        MeetingTranscriptSegment(id: UUID(), start: .init(value: Int64(start * 1000), timescale: 1000),
                                 end: .init(value: Int64(end * 1000), timescale: 1000), sourceTrackID: session.audioTracks[0].id,
                                 speakerID: nil, text: "synthetic", revision: 0, status: .final, overlap: .none, completeness: .complete)
    }

    private func manifest(_ session: MeetingSession, in directory: URL) throws -> MeetingAnalysisManifest {
        let request = MeetingBackendRequest(attemptID: UUID(), session: session, sessionDirectory: directory,
                                            configuration: MeetingFinalProcessingConfiguration(languageCode: "en"))
        return try MeetingAnalysisManifestBuilder(
            plan: MeetingBackendPlan(request: request, descriptor: MeetingParakeetNemotronBackend.descriptor),
            observer: MeetingChunkAudioObserver(sessionDirectory: directory), analysisSampleRate: 16_000
        ).build()
    }

    /// What a transcription of this recording would hear, through both of its readers.
    private func materialized(_ session: MeetingSession, in directory: URL) async throws -> [Float] {
        let manifest = try self.manifest(session, in: directory)
        XCTAssertTrue(manifest.allGaps.isEmpty)
        let track = try XCTUnwrap(manifest.tracks.first)
        var samples: [Float] = []
        for epoch in track.epochs {
            samples += try await MeetingEpochAudioMaterializer().materialize(epoch: epoch, track: track, manifest: manifest,
                                                                            sessionDirectory: directory).samples
            let replay = try await MeetingEpochAudioMaterializer().makeReplay(epoch: epoch, track: track, manifest: manifest,
                                                                             sessionDirectory: directory)
            XCTAssertEqual(replay.spanSamples.count, epoch.spanIDs.count)
        }
        return samples
    }

    private func samples(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: try XCTUnwrap(buffer.floatChannelData?[0]), count: Int(buffer.frameLength)))
    }

    /// Every 50 ms of every file holds the tone of that file.
    private func assertTones(_ samples: [Float], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Double(samples.count), Double(Self.tones.count * Self.fileSeconds * 16_000), accuracy: 32, file: file, line: line)
        for (index, tone) in Self.tones.enumerated() {
            let start = index * Self.fileSeconds * 16_000
            for window in stride(from: start + 800, to: start + Self.fileSeconds * 16_000 - 1_600, by: 800) where window + 800 <= samples.count {
                var real = 0.0, imaginary = 0.0
                for frame in window..<(window + 800) {
                    let phase = Double(frame) * 2 * .pi * tone / 16_000
                    real += Double(samples[frame]) * cos(phase)
                    imaginary += Double(samples[frame]) * sin(phase)
                }
                XCTAssertEqual(hypot(real, imaginary) / 800, 0.15, accuracy: 0.02, "At \(window / 16) ms", file: file, line: line)
            }
        }
    }
}

@MainActor
private final class SilentAudio: MeetingPlaybackAudioSessionControlling {
    func activate() throws {}
    func deactivate() {}
}

/// Writes the synthetic recording when it is stopped.
private final class Capture: MeetingCaptureControlling, @unchecked Sendable {
    private var directory: URL?
    private var track: MeetingAudioTrack?

    func preflightPermissions() async throws {}

    func start(session: MeetingSession, configuration: MeetingCaptureConfiguration, sessionDirectory: URL,
               eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
               liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?) async throws -> MeetingCaptureStartResult {
        let track = await MeetingAudioCompactionTests.track(session.timebase)
        self.directory = sessionDirectory
        self.track = track
        return MeetingCaptureStartResult(tracks: [track], firstPresentationTime: nil)
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        guard let directory = self.directory, let track = self.track else { throw CancellationError() }
        return try await MeetingCaptureStopResult(tracks: [MeetingAudioCompactionTests.write(track, into: directory)], stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

private final class Processing: MeetingProcessingControlling {
    private(set) var preparedSession: MeetingSessionID?

    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL,
                            checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void) async throws {
        self.preparedSession = session.id
    }

    func process(session: MeetingSession, sessionDirectory: URL,
                 progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        await progress(.transcribing)
        let track = session.audioTracks[0].id
        return MeetingProcessingResult(speakers: [], segments: [.init(
            id: UUID(), start: .init(value: 1, timescale: 1), end: .init(value: 3, timescale: 1), sourceTrackID: track, speakerID: nil,
            text: "synthetic words", revision: 0, status: .final, overlap: .none, completeness: .complete
        )], attempt: .init(id: UUID(), startedAt: Date(), completedAt: Date(), stage: .completed, pipelineVersion: 1))
    }
}

@MainActor
private final class Arbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { MeetingAudioActivityLease(id: UUID()) }
    func release(_ lease: MeetingAudioActivityLease) async {}
}

extension MeetingAudioChunkWriter {
    /// Records as versions before 0.9.3 did, a file for every chunk. The recorder still does this by itself where
    /// something else has the name of the recording's one file.
    static func withAFileForEachChunk(in directory: URL, _ make: () throws -> MeetingAudioChunkWriter) throws -> MeetingAudioChunkWriter {
        let taken = MeetingRecordingStream.url(in: directory)
        try FileManager.default.createDirectory(at: taken.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
        try Data("not a recording".utf8).write(to: taken)
        defer { try? FileManager.default.removeItem(at: taken) }
        return try make()
    }
}
