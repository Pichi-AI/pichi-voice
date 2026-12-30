#if os(macOS)
import CoreMedia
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
        XCTAssertNil(plan.video)
        let screen = MeetingVideoWindow(id: 42, processID: 0, bundleID: "", application: "", title: "display",
                                        generation: profile.generation, screenSelection: .display(display))
        var app = MeetingVideoWindow(id: 4, processID: 33, bundleID: "test.app", application: "Demo", title: "Test",
                                     generation: profile.generation, screenSelection: .application(display, startedMicros: 8))
        var window = app
        window.screenSelection = .window(startedMicros: 8)
        plan.targets = [screen, app, window]
        XCTAssertNil(plan.video, "Enumerating screens is not consent to the first display")
        plan.choose(0)
        XCTAssertEqual(plan.video, screen)
        plan.change(.region)
        XCTAssertNil(plan.video)
        plan.choose(0)
        XCTAssertNil(plan.video)
        plan.region = CGRect(x: 29, y: 72, width: 410, height: 246)
        let region = try XCTUnwrap(plan.video)
        XCTAssertEqual(region.screenTarget, .region)
        XCTAssertEqual(region.sourceRect, plan.region)
        plan.choose(1)
        XCTAssertNil(plan.region)
        XCTAssertNil(plan.video)
        plan.change(.window)
        XCTAssertNil(plan.video)
        plan.choose(0)
        XCTAssertEqual(plan.video, window)
        plan.change(.application)
        plan.choose(0)
        XCTAssertEqual(plan.video, app)

        var draft = MeetingTranscriptionSetupDraft(defaults: .unconfigured, autoDetectEnabled: false, browserDetectionEnabled: false, fallbackLanguageCode: "en")
        draft.mode = .inRoom
        let mic = MeetingMicrophoneIdentity(captureDeviceID: "mic", displayName: "Microphone")
        draft.chooseMicrophone(mic)
        let sound = MeetingApplicationIdentity(bundleIdentifier: "test.app", processID: 33, displayName: "Demo")
        var apps: [MeetingApplicationOption] = []
        func selection(_ target: MeetingVideoWindow?, microphoneOff: Bool) -> MeetingRecordingSelection? {
            MeetingRecordingSelection(
                draft: draft,
                microphoneOff: microphoneOff,
                microphones: [.init(identity: mic)],
                applications: apps,
                video: target,
                quality: .p1080
            )
        }
        XCTAssertNil(selection(nil, microphoneOff: true))
        XCTAssertEqual(selection(nil, microphoneOff: false)?.microphone, mic)
        for target in [screen, app, window, region] {
            let room = try XCTUnwrap(selection(target, microphoneOff: false))
            XCTAssertEqual(room.video, target)
            XCTAssertEqual(room.microphone, mic)
            XCTAssertNil(room.audio)
            XCTAssertTrue(room.warnsAboutCallMute)
            XCTAssertFalse(try XCTUnwrap(selection(target, microphoneOff: true)).warnsAboutCallMute)
            if target.screenTarget == .window {
                XCTAssertFalse(try XCTUnwrap(room.video).matchesWindow(id: 4, pid: 33, title: "Other tab"))
                let silentWindow = try XCTUnwrap(selection(target, microphoneOff: true)?.movieWithoutMicrophone)
                XCTAssertFalse(silentWindow.video.matchesWindow(id: 4, pid: 33, title: "Other tab"))
            }
            XCTAssertNil(room.movieWithoutMicrophone)
            let silent = try XCTUnwrap(selection(target, microphoneOff: true)?.movieWithoutMicrophone)
            XCTAssertNoThrow(try silent.validate(for: profile))
            XCTAssertEqual(silent.video, target)
            XCTAssertFalse(silent.hasAudio)
        }
        draft.mode = .onlineCall
        draft.chooseSystemAudio()
        let system = try XCTUnwrap(selection(window, microphoneOff: true)?.movieWithoutMicrophone)
        guard case .systemAudio = system.sound else { return XCTFail("System audio missing") }
        XCTAssertNil(system.microphone)
        draft.chooseApplication(sound)
        XCTAssertNil(selection(window, microphoneOff: true), "A missing app cannot broaden audio")
        apps = [.init(identity: sound)]
        let call = try XCTUnwrap(selection(window, microphoneOff: false))
        XCTAssertEqual(call.audio, .init(application: sound))
        XCTAssertEqual(call.video, window)
        XCTAssertFalse(call.warnsAboutCallMute)
        let muted = try XCTUnwrap(selection(window, microphoneOff: true)?.movieWithoutMicrophone)
        XCTAssertEqual(call.video, muted.video)
        XCTAssertTrue(muted.video.matchesWindow(id: 4, pid: 33, title: "Test"))
        XCTAssertFalse(muted.video.matchesWindow(id: 4, pid: 33, title: "Private tab"))
        XCTAssertFalse(muted.video.matchesSource(currentDisplay: nil, startedMicros: 9))
        XCTAssertFalse(system.video.matchesWindow(id: 4, pid: 33, title: "Private tab"))
        XCTAssertNil(call.movieWithoutMicrophone)
        let videoOnly = try XCTUnwrap(selection(app, microphoneOff: true)?.movieWithoutMicrophone)
        guard case let .application(selected) = videoOnly.sound else { return XCTFail("Expected app audio") }
        XCTAssertEqual(selected, sound)
        XCTAssertNoThrow(try videoOnly.validate(for: profile))
        let bundle = try XCTUnwrap(MeetingRecordingSourceResolver.applicationChoices(from: [sound]).first)
        draft.chooseApplication(bundle)
        apps.append(.init(identity: bundle))
        XCTAssertNotNil(selection(app, microphoneOff: true))
        apps.append(.init(identity: .init(bundleIdentifier: sound.bundleIdentifier, processID: 34, displayName: "Second")))
        XCTAssertNil(selection(app, microphoneOff: true))
        app.screenSelection = nil
        let invalid = MeetingScreenRecorder.Request(video: app, sound: nil, microphone: nil, quality: .p720)
        XCTAssertThrowsError(try invalid.validate(for: profile))
    }

    func testRoomAndCallUseTheFrozenAudioClockAndCallTitleBinding() throws {
        let timebase = MeetingTimebaseMetadata(startedHostTime: 123_000_000_000, machTimebaseNumerator: 1, machTimebaseDenominator: 1)
        let clock = try MeetingRecordingClock(timebase: timebase)
        let mic = clock.source(UUID())
        XCTAssertEqual(MeetingWindowVideoCapture.origin(in: [.microphone: mic]), clock.origin)
        XCTAssertEqual(MeetingWindowVideoCapture.origin(in: [.microphone: mic, .applicationAudio: clock.source(UUID())]), clock.origin)
        XCTAssertNil(MeetingWindowVideoCapture.origin(in: [:]))
        let window = MeetingVideoWindow(
            id: 4,
            processID: 33,
            bundleID: "test.app",
            application: "Demo",
            title: "Test",
            generation: UUID(),
            screenSelection: .window(startedMicros: 8)
        )
        let call = window
        XCTAssertTrue(call.matchesWindow(id: 4, pid: 33, title: "Test"))
        XCTAssertFalse(call.matchesWindow(id: 4, pid: 33, title: "Other tab"))
        XCTAssertFalse(call.matchesSource(currentDisplay: nil, startedMicros: 9))
        XCTAssertFalse(window.matchesWindow(id: 4, pid: 33, title: "Changed"))
    }

    func testHeldVideoIsShownUntilThePictureReturnsOrTheVideoEnds() {
        let recorder = MeetingScreenRecorder()
        recorder.show(.waiting, hasAudio: true)
        XCTAssertTrue(recorder.onHold)
        XCTAssertNil(recorder.failure, "The recording goes on")
        recorder.show(.recording, hasAudio: true)
        XCTAssertFalse(recorder.onHold)
        XCTAssertEqual(recorder.phase, .recording)
        XCTAssertNotNil(recorder.began)
        recorder.show(.waiting, hasAudio: true)
        recorder.show(.windowChanged, hasAudio: true)
        XCTAssertFalse(recorder.onHold)
        XCTAssertEqual(recorder.phase, .audioOnly)
        XCTAssertEqual(recorder.failure, MeetingWindowMovie.Status.windowChanged.message)
    }

    func testRepairSkipsDisabledMicrophoneWhenBothPermissionsAreMissing() {
        var readiness = MeetingSetupReadiness.checking
        readiness.showMicrophoneSettingsAction = true
        readiness.showScreenRecordingSettingsAction = true
        var actions: [String] = []
        func repair(off: Bool) {
            readiness.repairAccess(microphoneOff: off, repair: { actions.append("microphone") }, screen: { actions.append("screen") })
        }
        repair(off: true)
        XCTAssertEqual(actions, ["screen"])
        readiness.showScreenRecordingSettingsAction = false
        repair(off: true)
        XCTAssertEqual(actions, ["screen"])
        repair(off: false)
        XCTAssertEqual(actions, ["screen", "microphone"])
    }

    func testAccessButtonAppearsOnlyWhenItCanAct() {
        var readiness = MeetingSetupReadiness.checking
        readiness.showScreenRecordingSettingsAction = true
        readiness.sourceIssue = .requestMicrophone
        XCTAssertNil(readiness.accessIssue(microphoneOff: false), "Nothing to repair while the sources are being checked")
        XCTAssertEqual(readiness.accessIssue(microphoneOff: true), .screenSettings)
        readiness.isCheckingSources = false
        readiness.activityReady = true
        XCTAssertEqual(readiness.accessIssue(microphoneOff: false), .requestMicrophone)
        readiness.showScreenRecordingSettingsAction = false
        XCTAssertNil(readiness.accessIssue(microphoneOff: true), "A microphone problem is not shown when the microphone is off")
    }

    func testCountdownCommitsOnceAndRejectsCancellationAndLostConsent() async {
        let timer = MeetingRecordingCountdown(tick: { await Task.yield() })
        var count = 0
        timer.begin(delay: 3, admitted: { true }) { count += 1 }
        XCTAssertEqual(timer.seconds, 3)
        timer.begin(delay: 0, admitted: { true }) { count += 100 }
        timer.cancel()
        await Task.yield()
        XCTAssertNil(timer.seconds)
        XCTAssertEqual(count, 0)
        var checks = 0
        timer.begin(delay: 3, admitted: { checks += 1; return checks == 1 }) { count += 1 }
        for _ in 0..<100 where timer.seconds != nil { await Task.yield() }
        XCTAssertNil(timer.seconds)
        XCTAssertEqual(count, 0)
        timer.begin(delay: 3, admitted: { true }) { count += 1 }
        for _ in 0..<100 where timer.seconds != nil { await Task.yield() }
        XCTAssertEqual(count, 1)
        XCTAssertNil(timer.seconds)
        timer.begin(delay: 0, admitted: { true }) { count += 1 }
        XCTAssertEqual(count, 2)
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
