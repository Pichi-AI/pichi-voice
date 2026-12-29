#if os(macOS)
import Foundation
@testable import FluidVoice_Debug
import XCTest

@MainActor
final class MeetingScreenRecorderTests: XCTestCase {
    func testSourceAndSoundChoicesBecomeOneExplicitRequest() throws {
        let profile = PrivateProfileStorage.current
        let display = MeetingVideoWindow.Display(id: 42, bounds: .init(rect: CGRect(x: -800, y: 0, width: 800, height: 600)),
                                                 rotation: 0, serial: 77)
        var plan = MeetingScreenPlan()
        XCTAssertNil(plan.request)
        let screen = MeetingVideoWindow(id: 42, processID: 0, bundleID: "", application: "", title: "display",
                                        generation: profile.generation, screenSelection: .display(display))
        var app = MeetingVideoWindow(id: 4, processID: 33, bundleID: "test.app", application: "Demo", title: "Test",
                                     generation: profile.generation, screenSelection: .application(display, startedMicros: 8))
        var window = app
        window.screenSelection = .window(startedMicros: 8)
        plan.targets = [screen, app, window]
        let silent = try XCTUnwrap(plan.request)
        XCTAssertNoThrow(try silent.validate(for: profile))
        XCTAssertFalse(silent.hasAudio)
        plan.change(.region)
        XCTAssertNil(plan.request)
        plan.region = CGRect(x: 29, y: 72, width: 410, height: 246)
        let region = try XCTUnwrap(plan.request)
        XCTAssertEqual(region.video.screenTarget, .region)
        XCTAssertEqual(region.video.sourceRect, plan.region)
        plan.choose(1)
        XCTAssertNil(plan.region)
        XCTAssertNil(plan.request)
        plan.change(.window)
        plan.soundIndex = -2
        guard case .systemAudio = plan.request?.sound else { return XCTFail("System audio missing") }
        XCTAssertEqual(plan.request?.video, window)
        XCTAssertNil(plan.request?.microphone)
        plan.change(.application)
        plan.soundIndex = 0
        XCTAssertNil(plan.request, "A missing audio app must not fall back to all sound")
        let sound = MeetingApplicationIdentity(bundleIdentifier: "test.app", processID: 33, displayName: "Demo")
        plan.applications = [sound]
        plan.microphoneIndex = 0
        XCTAssertNil(plan.request)
        plan.microphones = [.init(captureDeviceID: "input", displayName: "Mic")]
        let both = try XCTUnwrap(plan.request)
        XCTAssertEqual(both.video, app)
        XCTAssertEqual(both.microphone?.captureDeviceID, "input")
        guard case let .application(selected) = both.sound else { return XCTFail("Expected app audio") }
        XCTAssertEqual(selected, sound)
        XCTAssertNoThrow(try both.validate(for: profile))
        app.screenSelection = nil
        let invalid = MeetingScreenRecorder.Request(video: app, sound: nil, microphone: nil, quality: .p720)
        XCTAssertThrowsError(try invalid.validate(for: profile))
    }

    func testNoImplicitPermissionsAndNoFileReplacement() throws {
        for mask in 0..<16 {
            let allowed = MeetingScreenRecorder.preferencesAllowVideo(
                save: mask & 1 == 1, encrypt: mask & 2 != 0, mask: mask & 4 != 0, clean: mask & 8 != 0)
            XCTAssertEqual(allowed, mask == 1)
        }
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let id = UUID()
        let files = try MeetingScreenRecorder.files(id: id, movies: parent)
        XCTAssertFalse(MeetingScreenRecorder.hasMedia(in: files.work))
        XCTAssertEqual(files.movie.pathExtension, "mov")
        XCTAssertEqual(files.movie.deletingLastPathComponent().standardizedFileURL, files.work.standardizedFileURL)
        XCTAssertThrowsError(try MeetingScreenRecorder.checkSpace(at: files.work, limit: 1, used: 1_000_000_000)) { error in
            XCTAssertEqual(error as? MeetingWindowMovie.Status, .limitReached)
        }
        let data = Data("synthetic audio".utf8)
        try data.write(to: files.work.appendingPathComponent("tracks/recording.mp4"))
        XCTAssertTrue(MeetingScreenRecorder.hasMedia(in: files.work))
        XCTAssertThrowsError(try MeetingScreenRecorder.files(id: id, movies: parent))
        XCTAssertEqual(try Data(contentsOf: files.work.appendingPathComponent("tracks/recording.mp4")), data)
        XCTAssertTrue(MeetingScreenRecorder.Phase.recording.stoppable)
        XCTAssertTrue(MeetingScreenRecorder.Phase.audioOnly.stoppable)
        XCTAssertFalse(MeetingScreenRecorder.Phase.finishing.stoppable)
    }
}
#endif
