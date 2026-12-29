#if os(macOS)
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

final class MeetingScreenAudioTests: XCTestCase {
    private final nonisolated class Capture: MeetingCaptureRuntime, @unchecked Sendable {
        var captureScope: MeetingCaptureScope? { nil }
        private let lock = NSLock()
        private var events: [String] = []
        var log: [String] { self.lock.withLock { self.events } }
        func record(_ event: String) { self.lock.withLock { self.events.append(event) } }
        func start() async throws { self.record("start") }
        func stop() async throws { self.record("stop") }
        func drainEchoCapture() {}
    }

    func testExplicitSourcesCreateOnlyTheirOwnTracksAndDoNotOpenAnUnselectedMicrophone() async throws {
        let app = MeetingApplicationIdentity(bundleIdentifier: "test.screen", processID: 42, displayName: "Example")
        let mic = MeetingMicrophoneIdentity(captureDeviceID: "fixture", displayName: "Test input")
        let sources: [MeetingApplicationAudioSource?] = [nil, .systemAudio, .application(app)]
        for source in sources {
            for enabled in [false, true] {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: directory) }
                let capture = Capture()
                let audio = MeetingScreenAudio(permission: { capture.record("permission") }, factory: { _, microphone, writers, _ in
                    XCTAssertEqual(microphone != nil, enabled)
                    XCTAssertEqual(writers[.microphone] != nil, enabled)
                    XCTAssertEqual(writers[.applicationAudio] != nil, source != nil)
                    return capture
                })
                let origin = CMClockGetTime(CMClockGetHostTimeClock())
                try await audio.start(directory: directory, source: source, microphone: enabled ? mic : nil, origin: origin)
                let tracks = try await audio.stop()
                let repeated = try await audio.stop()
                XCTAssertEqual(tracks, repeated)
                XCTAssertEqual(tracks.count, (enabled ? 1 : 0) + (source == nil ? 0 : 1))
                XCTAssertEqual(capture.log, enabled ? ["permission", "start", "stop"] : (source == nil ? [] : ["start", "stop"]))
                for track in tracks {
                    XCTAssertEqual(track.timebase.startedHostTime, CMClockConvertHostTimeToSystemUnits(origin))
                }
                if source == nil, !enabled { XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path)) }
            }
        }
    }

    func testDeniedInputNeverBeginsCaptureOrCreatesAudioFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let audio = MeetingScreenAudio(permission: { throw MeetingCaptureError.microphonePermissionDenied },
                                       factory: { _, _, _, _ in XCTFail("Unexpected device access"); return Capture() })
        do {
            try await audio.start(directory: directory, source: .systemAudio,
                                  microphone: .init(captureDeviceID: "fixture", displayName: "Mic"),
                                  origin: CMClockGetTime(CMClockGetHostTimeClock()))
            XCTFail("Permission refusal must reach the caller")
        } catch MeetingCaptureError.microphonePermissionDenied {}
        let tracks = try await audio.stop()
        XCTAssertTrue(tracks.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testStopDuringAsyncPreparationCannotStartTheLateMicrophone() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let capture = Capture()
        let preparing = expectation(description: "Waiting to start microphone")
        let audio = MeetingScreenAudio(permission: {}, factory: { _, _, _, _ in
            preparing.fulfill()
            do { try await Task.sleep(for: .seconds(4)) } catch {}
            return capture
        })
        let operation = Task {
            try await audio.start(directory: directory, source: nil,
                                  microphone: .init(captureDeviceID: "test", displayName: "Mic"),
                                  origin: CMClockGetTime(CMClockGetHostTimeClock()))
        }
        await fulfillment(of: [preparing], timeout: 1)
        operation.cancel()
        do { try await operation.value; XCTFail("Cancelled start succeeded") } catch is CancellationError {}
        _ = try await audio.stop()
        XCTAssertFalse(capture.log.contains("start"))
        XCTAssertEqual(capture.log.filter { $0 == "stop" }.count, 1)
    }

    func testLossReceiptCannotBeErasedByLaterSuccess() {
        let receipt = MeetingScreenAudio.Continuity()
        let id = UUID()
        receipt.observe(.trackHealth(trackID: id, health: .waiting))
        XCTAssertFalse(receipt.incomplete)
        receipt.observe(.interrupted(kind: .writerFailure, trackID: id, detail: nil))
        receipt.observe(.interrupted(kind: .sourceRecovered, trackID: id, detail: nil))
        XCTAssertTrue(receipt.incomplete)
    }
}
#endif
