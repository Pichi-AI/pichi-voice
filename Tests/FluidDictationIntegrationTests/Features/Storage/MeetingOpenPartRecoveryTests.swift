@testable import FluidVoice_Debug
import Foundation
import XCTest

final class MeetingOpenPartRecoveryTests: XCTestCase {
    /// A process dies before the final capsule. The part mark and checkpoint survive independently of the sound.
    func testRecoveryKeepsAvailableFramesAndCountsOnlyProvenLoss() async throws {
        for (buffers, checkpoint, lost) in [(1, 0, true), (300, 3, true), (300, 1, false)] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let (directory, _) = try await self.interruptRecording(in: root, buffers: buffers, checkpoint: checkpoint)
            let url = MeetingRecordingStream.url(in: directory)
            let available = try MeetingRecordingReader.lastFrame(of: url, track: 2)
            if buffers == 1 {
                XCTAssertLessThanOrEqual(available, 0)
            } else {
                XCTAssertTrue((48_000..<144_000).contains(available))
            }

            for _ in 0..<2 {
                let recovered = try await MeetingSessionStore(rootDirectory: root).loadRecoverable()
                let result = try XCTUnwrap(recovered.first), track = try XCTUnwrap(result.audioTracks.first)
                XCTAssertEqual(track.health.droppedSampleCount, lost ? 1 : 0)
                if lost { XCTAssertEqual(result.transcriptIsComplete, false) }
                XCTAssertEqual(track.chunks.compactMap { $0.captureAnalysisAsset?.frameCount }, available > 0 ? [available] : [])
                XCTAssertTrue(track.chunks.allSatisfy { $0.finalizationState == .finalized })
            }
        }
    }

    /// A fresh digest of damaged packets would make the damage look legitimate on every following launch.
    func testDamagedFragmentNeverBecomesReadyFromAMarkOrPartialJournal() async throws {
        for journal in [false, true] {
            for damagedIndex in [0, 2] {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                defer { try? FileManager.default.removeItem(at: root) }
                let (directory, session) = try await self.interruptRecording(in: root, buffers: 500)
                let trackID = try XCTUnwrap(session.audioTracks.first?.id)
                let ledger = MeetingAudioChunkLedgerStore(sessionDirectory: directory)
                let url = MeetingRecordingStream.url(in: directory)
                let (file, contents) = try MeetingRecordingLibrary.open(url)
                close(file)
                let runs = try XCTUnwrap(contents.runs[2])
                let run = try XCTUnwrap(runs.dropFirst(damagedIndex).first)
                XCTAssertGreaterThanOrEqual(runs.count, max(3, damagedIndex + 2))
                let lead = try XCTUnwrap(contents.tracks.first { $0.number == 2 }?.leadIn)
                let end = run.firstPacket * MeetingRecordingContainer.framesPerPacket - lead
                let prefix = end > 0 ? try MeetingRecordingLibrary.extent(of: url, track: 2, frames: 0..<end) : nil
                if journal {
                    let partial = try self.openPart(in: directory)
                    try ledger.writeCapture(.init(trackID: trackID, kind: .microphone, chunk: partial))
                }
                var damaged = try Data(contentsOf: url)
                damaged[Int(run.offset)] ^= 0xff
                try damaged.write(to: url)
                XCTAssertThrowsError(try MeetingRecordingStream.recover(sessionDirectory: directory)) {
                    XCTAssertEqual($0 as? MeetingRecordingContainer.Failure, .damaged)
                }
                if journal {
                    let loaded = try await MeetingSessionStore(rootDirectory: root).load(id: session.id)
                    XCTAssertEqual(loaded?.audioTracks.first?.chunks.first?.finalizationState, .writing)
                }
                for _ in 0..<2 {
                    let recovered = try await MeetingSessionStore(rootDirectory: root).loadRecoverable()
                    let result = try XCTUnwrap(recovered.first)
                    let track = try XCTUnwrap(result.audioTracks.first)
                    XCTAssertEqual(track.health.droppedSampleCount, 1)
                    XCTAssertEqual(result.transcriptIsComplete, false)
                    let saved = try ledger.readCaptures(trackID: trackID, kind: .microphone)
                    for chunks in [track.chunks, saved] {
                        let ready = chunks.filter { $0.finalizationState == .finalized || $0.captureAnalysisAsset?.presence == .ready }
                        if let prefix {
                            XCTAssertEqual(ready.count, 1)
                            XCTAssertEqual(ready.first?.captureAnalysisAsset?.frameCount, end)
                            XCTAssertEqual(ready.first?.sha256, prefix.sha256)
                        } else {
                            XCTAssertTrue(ready.isEmpty)
                        }
                    }
                    XCTAssertEqual(try Data(contentsOf: url), damaged)
                }
            }
        }
    }

    /// A later chunk with its own original digest is still usable, even when the file cannot be repaired.
    func testRecoveryKeepsIndependentlyVerifiedSoundAfterDamage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (directory, session) = try await self.interruptRecording(in: root, buffers: 500)
        let trackID = try XCTUnwrap(session.audioTracks.first?.id)
        let ledger = MeetingAudioChunkLedgerStore(sessionDirectory: directory)
        let url = MeetingRecordingStream.url(in: directory)
        let (file, contents) = try MeetingRecordingLibrary.open(url)
        close(file)
        let runs = try XCTUnwrap(contents.runs[2])
        let affected = try XCTUnwrap(runs.dropFirst(2).first)
        let intact = try XCTUnwrap(runs.dropFirst(3).first)
        let lead = try XCTUnwrap(contents.tracks.first { $0.number == 2 }?.leadIn)
        let split = intact.firstPacket * MeetingRecordingContainer.framesPerPacket - lead
        var first = try self.openPart(in: directory)
        var second = first
        first.captureAnalysisAsset?.frameCount = split
        first.presentationEnd = .init(value: split, timescale: 48_000)
        second.id = UUID()
        second.sequence = 1
        second.captureAnalysisAsset?.startFrame = split
        second.captureAnalysisAsset?.frameCount = contents.lastFrame(of: 2) - split
        second.presentationStart = first.presentationEnd
        for chunk in [first, second] {
            try ledger.writeCapture(.init(trackID: trackID, kind: .microphone, chunk: chunk.recovered(in: directory)))
        }
        let before = try ledger.readCaptures(trackID: trackID, kind: .microphone)
        var damaged = try Data(contentsOf: url)
        damaged[Int(affected.offset)] ^= 0xff
        try damaged.write(to: url)
        for _ in 0..<2 {
            let recovered = try await MeetingSessionStore(rootDirectory: root).loadRecoverable()
            let result = try XCTUnwrap(recovered.first)
            let track = try XCTUnwrap(result.audioTracks.first)
            XCTAssertEqual(track.health.droppedSampleCount, 1)
            XCTAssertEqual(result.transcriptIsComplete, false)
            XCTAssertEqual(track.chunks.map(\.finalizationState), [.failed, .finalized])
            XCTAssertEqual(track.chunks.last, before.last)
            XCTAssertEqual(try ledger.readCaptures(trackID: trackID, kind: .microphone), before)
            XCTAssertEqual(try Data(contentsOf: url), damaged)
        }
    }

    func testCancelledInspectionDoesNotRecordLossOrRewriteAHealthySession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (directory, session) = try await self.interruptRecording(in: root, buffers: 400)
        let store = MeetingSessionStore(rootDirectory: root)
        let recovered = try await store.loadRecoverable()
        let track = try XCTUnwrap(recovered.first?.audioTracks.first)
        XCTAssertEqual(track.chunks.first?.finalizationState, .finalized)
        XCTAssertEqual(track.health.droppedSampleCount, 0)
        let urls = [directory.appendingPathComponent("session.json"), MeetingRecordingStream.url(in: directory)]
        let before = try urls.map { try Data(contentsOf: $0) }
        let id = session.id
        enum Inspection: CaseIterable { case recovery, recording, catalog }
        for inspection in Inspection.allCases {
            try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                do {
                    switch inspection {
                    case .recovery: _ = try await store.loadRecoverable()
                    case .recording: _ = try await store.load(id: id)
                    case .catalog: _ = try await store.loadAll()
                    }
                    XCTFail("Cancellation of \(inspection) must reach the caller")
                } catch is CancellationError {}
            }.value
            XCTAssertEqual(try urls.map { try Data(contentsOf: $0) }, before)
        }
        let reloaded = try await MeetingSessionStore(rootDirectory: root).load(id: id)
        XCTAssertEqual(reloaded?.audioTracks.first?.chunks, track.chunks)
        XCTAssertEqual(reloaded?.audioTracks.first?.health.droppedSampleCount, 0)
    }

    private func openPart(in directory: URL) throws -> MeetingAudioChunk {
        let parts = try MeetingRecordingReader.openParts(in: directory, kind: .microphone, except: [], usesHostClock: false) {
            XCTFail("Unexpected loss before damage")
        }
        return try XCTUnwrap(parts.first)
    }

    private func interruptRecording(in root: URL, buffers: Int, checkpoint: Int = 0) async throws -> (URL, MeetingSession) {
        let store = MeetingSessionStore(rootDirectory: root)
        let clock = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        let config = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic", microphone: .init(captureDeviceID: "m", displayName: "M"))
        var session = MeetingSession(configuration: config, timebase: clock)
        session.state = .recording
        session.audioTracks = [.init(id: UUID(), kind: .microphone, sourceIdentifier: "m", sourceDisplayName: "M", format: nil, timebase: clock, health: .waiting, chunks: [])]
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        let url = MeetingRecordingStream.url(in: directory)
        let format = MeetingAudioFormat(codec: "lpcm-f32", sampleRate: 48_000, channelCount: 1, bitRate: nil)
        let start = MeetingMediaTime(value: 0, timescale: 10)
        let path = MeetingRecordingStreamSink.relativePath
        let intent = MeetingAudioChunkLedgerIntent(chunkID: UUID(), sequence: 0, canonicalStart: start, producerEpoch: 0, sourceFormat: format, partialRelativeFilePath: path, createdAt: Date())
        let ledger = MeetingAudioChunkLedgerStore(sessionDirectory: directory)
        try ledger.writeIntent(intent)
        do {
            let stream = MeetingRecordingStream(url: url)
            for index in 0..<buffers {
                let added = try stream.append(Data(count: 480 * 4), sampleRate: 48_000, channelCount: 1, source: .microphone, startingPartAt: index == 0 ? 0 : nil)
                if index == 0 {
                    let mark = MeetingRecordingPart(track: 2, firstFrame: added.firstFrame, origin: 0, intent: intent)
                    try stream.mark(JSONEncoder().encode(mark))
                }
            }
            // Deliberately leave the last AAC packets in memory, as on an abrupt exit.
        }
        if checkpoint > 0 {
            let frames = Int64(checkpoint * 48_000), time = MeetingMediaTime(value: Int64(checkpoint), timescale: 1)
            let saved = MeetingAudioChunkLedgerCheckpoint(chunkID: intent.chunkID, expectedFrames: frames, writtenFrames: frames, lastCanonicalPTS: time, updatedAt: Date())
            try ledger.writeCheckpoint(saved, for: intent.chunkID)
        }
        return (directory, session)
    }
}
