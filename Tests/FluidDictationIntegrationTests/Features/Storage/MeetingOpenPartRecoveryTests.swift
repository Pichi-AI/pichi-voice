@testable import FluidVoice_Debug
import Foundation
import XCTest

final class MeetingOpenPartRecoveryTests: XCTestCase {
    /// A process dies before the final capsule. The part mark and checkpoint survive independently of the sound.
    func testRecoveryKeepsAvailableFramesAndCountsOnlyProvenLoss() async throws {
        for (buffers, checkpoint, lost) in [(1, 0, true), (300, 3, true), (300, 1, false)] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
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
}
