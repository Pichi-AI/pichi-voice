import CoreMedia
import PichiCallObservation
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: the coordinator's own call-link reader. A recording of all computer audio names no captured app,
/// so the call that auto-detection confirmed stands in, and the real reader maps a desktop conferencing app
/// to its service without touching the app or the system. The doubles below are copies of the private ones in
/// MeetingCalendarOwnershipPichiTests.swift.
@MainActor
final class MeetingCallLinkDefaultReaderPichiTests: XCTestCase {
    @MainActor private final class ObservedTab: BrowserTabReading {
        var tab: BrowserTabURL?
        func frontmostTabURL(bundleIdentifier: String, processID: Int32) async -> BrowserTabURL? {
            guard bundleIdentifier == "com.google.Chrome", processID == 35 else { return nil }
            return self.tab
        }
    }

    func testCallRoomComesFromVerifiedConnectionAndNeverFromAWaitingPage() async {
        let app = MeetingApplicationIdentity(bundleIdentifier: "com.google.Chrome", processID: 35, displayName: "Chrome")
        let reader = ObservedTab()
        for (host, path, module, room) in [
            ("sample.ktalk.ru", "/weekly", "kontur-talk", "sample/weekly"),
            ("teams.microsoft.com", "/meet/1234567890123", "microsoft-teams", "1234567890123"),
            ("telemost.yandex.ru", "/j/12345678901234", "yandex-telemost", "12345678901234"),
            ("meet.google.com", "/abc-defg-hij", "google-meet", "abc-defg-hij")
        ] {
            reader.tab = .init(host: host, path: path)
            let parked = await MeetingCallLinkReader.read(app, reader: reader)
            XCTAssertNil(parked)
            reader.tab?.callState = .inCall
            reader.tab?.communicationModuleID = module
            reader.tab?.communicationCallState = .prejoin
            let preview = await MeetingCallLinkReader.read(app, reader: reader)
            XCTAssertNil(preview)
            reader.tab?.communicationCallState = .inCall
            let connected = await MeetingCallLinkReader.read(app, reader: reader)
            XCTAssertEqual(connected?.room, room, host)
            reader.tab?.communicationModuleID = "zoom"
            let mismatch = await MeetingCallLinkReader.read(app, reader: reader)
            XCTAssertNil(mismatch)
        }
    }

    func testDetectedDesktopCallIsRecordedWithoutAnyCalendarEvent() async throws {
        let previous = PrivateProfileStorage.current
        let previousAdmitted = PrivateProfileStorage.acceptsNewWork
        defer {
            PrivateProfileStorage.select(previous)
            if !previousAdmitted { PrivateProfileStorage.closeAdmission() }
        }
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID()))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingCallLinkDefaultReaderPichiTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let provider = EmptyCalendarProvider()
        let capture = StubCaptureController()
        // A recording of computer audio starts with one track per source, before any chunk exists.
        let startTracks = [Self.track(.applicationAudio, chunks: []), Self.track(.microphone, chunks: [])]
        capture.startResult = MeetingCaptureStartResult(tracks: startTracks, firstPresentationTime: nil)
        // No `readCallLink`: the coordinator's own reader runs. Zoom is a desktop app, so it needs no tab or permission.
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: directory), capture: capture,
            processing: StubProcessingController(), audioArbiter: StubArbiter(),
            settings: try PichiMeetingEnglishSpeechSettings.make(),
            calendarProvider: provider, isCalendarEnabled: { true },
            detectedCallApplication: { MeetingApplicationIdentity(bundleIdentifier: "us.zoom.xos", processID: 321, displayName: "Zoom") },
            calendarRetryDelays: []
        )
        
        var configuration = MeetingCaptureConfiguration(
            mode: .systemAudio, title: "Synthetic call",
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
        )
        configuration.application = nil
        let started = try await coordinator.startRecording(configuration: configuration)
        for _ in 0..<400 where coordinator.activeSession?.callLink == nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(coordinator.activeSession?.callLink, MeetingCallLink(service: .zoom))
        XCTAssertNil(coordinator.activeSession?.calendarLink, "No calendar event exists to link")
        XCTAssertEqual(coordinator.state, .recording(started.id), "Reading the call never disturbs capture")

        let stopTracks = startTracks.map { track in Self.track(track.kind, id: track.id, chunks: [Self.finalizedChunk(for: track.kind)]) }
        capture.stopResult = MeetingCaptureStopResult(tracks: stopTracks, stoppedAt: Date())
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(completed.callLink, MeetingCallLink(service: .zoom))
    }

    func testTheRealReaderMapsADesktopAppToItsServiceAndIgnoresOtherApps() async {
        let zoom = MeetingApplicationIdentity(bundleIdentifier: "us.zoom.xos", processID: 321, displayName: "Zoom")
        let link = await MeetingCallLinkReader.read(zoom)
        XCTAssertEqual(link, MeetingCallLink(service: .zoom))
        let notes = MeetingApplicationIdentity(bundleIdentifier: "com.apple.Notes", processID: nil, displayName: "Notes")
        let none = await MeetingCallLinkReader.read(notes)
        XCTAssertNil(none, "An app that is neither a call service nor a browser has no call")
    }

    private static func finalizedChunk(for kind: MeetingAudioTrackKind) -> MeetingAudioChunk {
        MeetingAudioChunk(
            id: UUID(), sequence: 0, relativeFilePath: "tracks/\(kind.rawValue)/chunk_0.caf",
            presentationStart: MeetingMediaTime(value: 0, timescale: 1000), presentationEnd: MeetingMediaTime(value: 1000, timescale: 1000),
            discontinuities: [], sha256: "abc123", byteCount: 128, finalizationState: .finalized
        )
    }

    private static func track(_ kind: MeetingAudioTrackKind, id: UUID = UUID(), chunks: [MeetingAudioChunk]) -> MeetingAudioTrack {
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        return MeetingAudioTrack(id: id, kind: kind, sourceIdentifier: kind.rawValue, sourceDisplayName: kind.rawValue,
                                 format: nil, timebase: timebase, health: .waiting, chunks: chunks)
    }
}

nonisolated private struct EmptyCalendarProvider: MeetingCalendarProviding {
    func access() -> MeetingCalendarAccess { .granted }
    func requestAccess() async throws -> Bool { true }
    func calendars() -> [MeetingCalendarSource] { [] }
    func events(from _: Date, to _: Date, excludingCalendarIDs _: Set<String>) -> [MeetingCalendarEvent] { [] }
}

private final class StubCaptureController: MeetingCaptureControlling, @unchecked Sendable {
    var startResult = MeetingCaptureStartResult(tracks: [], firstPresentationTime: nil)
    var stopResult: MeetingCaptureStopResult?

    func preflightPermissions() async throws {}

    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult {
        self.startResult
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        self.stopResult ?? MeetingCaptureStopResult(tracks: [], stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

private final class StubProcessingController: MeetingProcessingControlling {
    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        MeetingProcessingResult(
            speakers: [],
            segments: [],
            attempt: MeetingProcessingAttempt(
                id: UUID(), startedAt: Date(), completedAt: Date(), stage: .completed,
                pipelineVersion: MeetingProcessingPipeline.pipelineVersion, asrProvider: nil, asrModel: nil,
                diarizationModel: nil, lastCompletedTrackID: nil, errorCode: nil
            )
        )
    }
}

@MainActor
private final class StubArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
        MeetingAudioActivityLease(id: UUID())
    }

    func release(_ lease: MeetingAudioActivityLease) async {}
}
