import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// For weeks long calls lost minutes of the owner's voice in the privacy gate while the saved track reported no dropped
/// input. These tests follow the microphone from its capture clock through the gate into the real chunk writer.
final class MeetingMicrophoneLossReportTests: XCTestCase {
    private var directory = FileManager.default.temporaryDirectory

    override func setUpWithError() throws {
        self.directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingMicrophoneLossReport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: self.directory) }

    /// 4,830 ppm for 7.2 seconds is the lead that the built-in microphone reaches after two hours.
    func testTheSavedTrackIsCompleteWhileStampsRunAhead() async throws {
        let microphone = try MeetingSimulatedMicrophone(driftPPM: 4_830), events = CaptureEventRecorder()
        let writer = try self.writer(for: microphone, events: events)
        microphone.delivery = { writer.enqueue($0) }
        for _ in 0..<8 {
            try microphone.record(seconds: 0.9)
            _ = await writer.snapshot() // The writer lets at most ten seconds wait.
        }
        try microphone.finish()
        let track = await writer.stop()
        XCTAssertEqual(track.chunks.compactMap { $0.captureAnalysisAsset?.frameCount },
            [Int64(microphone.offered * MeetingSimulatedMicrophone.frames)], "One file holds every captured frame")
        XCTAssertEqual(track.chunks.flatMap(\.discontinuities).count, 0)
        XCTAssertEqual(track.health.droppedSampleCount, 0)
        XCTAssertEqual(events.coverageLosses, [])
    }

    func testAudioDroppedByTheGateCountsAsSkippedInputOfTheTrack() async throws {
        let microphone = try MeetingSimulatedMicrophone(driftPPM: 0), events = CaptureEventRecorder()
        let writer = try self.writer(for: microphone, events: events)
        // Audio that a mute keeps out is not lost.
        microphone.setAdmitted(false)
        try microphone.record(packets: 20)
        microphone.setAdmitted(true)
        try microphone.record(packets: 20)
        var health = await writer.snapshot().health
        XCTAssertEqual(health.droppedSampleCount, 0)
        XCTAssertEqual(events.coverageLosses, [])

        // No device clock runs seconds ahead, so the time of these packets against a mute is unproven.
        microphone.stampError = 5
        try microphone.record(packets: 20)
        health = await writer.snapshot().health
        XCTAssertEqual(health.droppedSampleCount, 1, "One run of dropped packets is one loss")
        XCTAssertNotEqual(health.status, .degraded, "The recording continues")
        XCTAssertEqual(events.coverageLosses, [microphone.trackID])
        _ = await writer.stop()
    }

    private func writer(for microphone: MeetingSimulatedMicrophone, events: CaptureEventRecorder) throws -> MeetingAudioChunkWriter {
        let track = MeetingAudioTrack(id: microphone.trackID, kind: .microphone, sourceIdentifier: "synthetic",
            sourceDisplayName: "Synthetic", format: nil, timebase: MeetingSimulatedMicrophone.timebase, health: .waiting, chunks: [])
        let writer = try MeetingAudioChunkWriter(track: track, sessionDirectory: self.directory, chunkDuration: 60,
            eventHandler: events.record, clockContext: microphone.context)
        MeetingCaptureEngine.reportLostAudio(of: microphone.gate, to: writer, eventHandler: events.record)
        return writer
    }
}

private final class CaptureEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [MeetingCaptureEvent] = []
    func record(_ event: MeetingCaptureEvent) { self.lock.withLock { self.events.append(event) } }
    /// The tracks of the coverage losses that the session owner has been told about.
    var coverageLosses: [MeetingAudioTrackID?] {
        self.lock.withLock {
            self.events.compactMap { event in
                guard case let .interrupted(.transcriptCoverageIncomplete, trackID, _) = event else { return nil }
                return trackID
            }
        }
    }
}
