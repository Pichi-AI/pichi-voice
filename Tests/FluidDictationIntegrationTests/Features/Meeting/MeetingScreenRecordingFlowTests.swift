#if os(macOS)
import AppKit
@preconcurrency import AVFoundation
@testable import FluidVoice_Debug
import os
import SwiftUI
import XCTest

/// Screen recording from the request to the saved movie, and the page around it. The screen, the microphone and the
/// meeting catalog are synthetic: nothing here reads the real screen or the user's recordings.
@MainActor
final class MeetingScreenRecordingFlowTests: XCTestCase {
    private typealias Status = MeetingWindowMovie.Status
    private var root: URL!
    private let profile = PrivateProfileStorage.current

    override func setUp() async throws {
        try await super.setUp()
        root = PichiMeetingUIFixtures.temporaryDirectory("MeetingScreenRecordingFlowTests")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    private final class Arbiter: MeetingAudioActivityArbitrating {
        var held = 0
        var taken = 0
        var refusal: Error?
        func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
            if let refusal { throw refusal }
            self.held += 1
            self.taken += 1
            return MeetingAudioActivityLease(id: UUID())
        }

        func release(_: MeetingAudioActivityLease) async { self.held -= 1 }
    }

    private final nonisolated class Screen: MeetingWindowVideoSource, @unchecked Sendable {
        private let state = OSAllocatedUnfairLock<(input: MeetingWindowVideoInput?, stops: Int)>(uncheckedState: (nil, 0))
        private let refused: OSAllocatedUnfairLock<Status?>
        init(refusal: Status? = nil) { self.refused = .init(initialState: refusal) }
        var refusal: Status? { get { self.refused.withLock { $0 } } set { self.refused.withLock { $0 = newValue } } }
        var input: MeetingWindowVideoInput? { self.state.withLockUnchecked { $0.input } }
        var stops: Int { self.state.withLockUnchecked { $0.stops } }
        func start(_ input: MeetingWindowVideoInput, quality: MeetingVideoQuality) async throws -> MeetingVideoEncoding {
            self.state.withLockUnchecked { $0.input = input }
            return MeetingVideoEncoding(size: CGSize(width: 1280, height: 720), quality: quality, screenRecording: true)
        }

        func verify() throws { if let refusal { throw refusal } }
        func restart(_: MeetingWindowVideoInput) async throws {}
        func acceptCurrentTitle() { self.refusal = nil }
        func stop() async { self.state.withLockUnchecked { $0.stops += 1 } }
    }

    private final nonisolated class Sound: MeetingCaptureRuntime, @unchecked Sendable {
        var captureScope: MeetingCaptureScope? { nil }
        private let running = OSAllocatedUnfairLock(initialState: false)
        var isRunning: Bool { self.running.withLock { $0 } }
        func start() async throws { self.running.withLock { $0 = true } }
        func stop() async throws { self.running.withLock { $0 = false } }
        func drainEchoCapture() {}
    }

    private func screenTarget(_ id: UInt32 = 42) -> MeetingVideoWindow.Display {
        .init(id: id, bounds: .init(rect: CGRect(x: 0, y: 0, width: 1280, height: 720)), rotation: 0, serial: id)
    }

    private func target(_ selection: MeetingVideoWindow.ScreenSelection, id: UInt32 = 42, application: String = "", title: String = "") -> MeetingVideoWindow {
        MeetingVideoWindow(
            id: id,
            processID: application.isEmpty ? 0 : 33,
            bundleID: application.isEmpty ? "" : "test.app",
            application: application,
            title: title,
            generation: self.profile.generation,
            screenSelection: selection
        )
    }

    private func request(sound: MeetingApplicationAudioSource? = nil, microphone: MeetingMicrophoneIdentity? = nil) -> MeetingScreenRecorder.Request {
        .init(video: self.target(.display(self.screenTarget())), sound: sound, microphone: microphone, quality: .p720)
    }

    private func parts(_ screen: Screen = Screen(), arbiter: Arbiter? = nil, sound: Sound = Sound(),
                       store: MeetingSessionStore? = nil) -> MeetingScreenRecorder.Parts {
        let arbiter = arbiter ?? Arbiter()
        let movies = self.root!
        var parts = MeetingScreenRecorder.Parts()
        parts.allowed = { true }
        parts.policy = { .init() }
        parts.microphoneAccess = { true }
        parts.arbiter = { arbiter }
        parts.files = { try MeetingScreenRecorder.files(id: $0, movies: movies) }
        parts.used = { _ in 0 }
        parts.audio = { MeetingScreenAudio(permission: {}, factory: { _, _, _, _ in sound }) }
        parts.source = { _ in screen }
        parts.save = { movie, id, startedAt, profile in
            let session = try await MeetingScreenHistory.session(movie: movie, id: id, startedAt: startedAt, profile: profile)
            try await store?.createScreenRecording(session, movie: movie) { true }
            return session
        }
        return parts
    }

    private func wait(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(60)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Waited in vain: " + what)
                throw Status.unavailable
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func picture(_ value: Int32) throws -> CVPixelBuffer {
        var image: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, attributes, &image), kCVReturnSuccess)
        let frame = try XCTUnwrap(image)
        CVPixelBufferLockBaseAddress(frame, [])
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)), value, CVPixelBufferGetDataSize(frame))
        return frame
    }

    /// Shows changing pictures until the recorder says that it records.
    private func show(on screen: Screen, _ recorder: MeetingScreenRecorder) async throws {
        try await self.wait("the screen to be asked for pictures") { screen.input != nil }
        let input = try XCTUnwrap(screen.input)
        var value: Int32 = 40
        try await self.wait("the first picture to be recorded") {
            value = value == 40 ? 200 : 40
            if let frame = try? self.picture(value) { input.offer(frame, at: CMClockGetTime(CMClockGetHostTimeClock())) }
            return recorder.phase == .recording
        }
        try await Task.sleep(for: .milliseconds(500))
        input.offer(try self.picture(120), at: CMClockGetTime(CMClockGetHostTimeClock()))
    }

    private func workFolders() -> [String] {
        let folder = self.root.appendingPathComponent("Pichi Voice")
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(".capture-") }
    }

    // MARK: - Recording

    func testAPictureWithoutSoundBecomesOneSavedMovieAndLeavesNoWorkingFiles() async throws {
        let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
        DebugLogger.setTestLogObserver { message, _, source, _ in
            if source == "MeetingWindowVideoCapture" { lines.withLock { $0.append(message) } }
        }
        defer { DebugLogger.setTestLogObserver(nil) }
        let screen = Screen(), arbiter = Arbiter()
        let store = MeetingSessionStore(rootDirectory: self.root.appendingPathComponent("Meetings"))
        let recorder = MeetingScreenRecorder(parts: self.parts(screen, arbiter: arbiter, store: store))
        var saved: [MeetingSession] = []
        let observation = recorder.savedRecording.sink { saved.append($0) }
        defer { observation.cancel() }
        recorder.start(self.request())
        XCTAssertEqual(recorder.phase, .starting)
        recorder.start(self.request())
        try await self.show(on: screen, recorder)
        XCTAssertNotNil(recorder.began)
        XCTAssertEqual(arbiter.held, 1)
        recorder.requestStop()
        XCTAssertEqual(recorder.phase, .finishing)
        recorder.requestStop()
        await recorder.finishBeforeExit()
        XCTAssertEqual(recorder.phase, .idle)
        XCTAssertNil(recorder.failure)
        XCTAssertNil(recorder.recovery)
        XCTAssertNil(recorder.began)
        XCTAssertEqual(arbiter.taken, 1, "The second start changes nothing")
        XCTAssertEqual(arbiter.held, 0)
        XCTAssertEqual(screen.stops, 1)
        XCTAssertEqual(saved.count, 1)
        let events = lines.withLock { $0 }
        XCTAssertTrue(events.contains("Meeting window_video target=display state=recording"))
        XCTAssertEqual(events.filter { $0.hasPrefix("Meeting window_video target=display frames=") }.count, 1)
        XCTAssertEqual(saved.first?.isScreenRecording, true)
        let history = try await store.loadHistoryList()
        XCTAssertEqual(history.map(\.id), saved.map(\.id))
        XCTAssertEqual(self.workFolders(), [])
    }

    func testSoundThatNeverArrivedKeepsTheOriginalTracksBesideTheSavedMovie() async throws {
        let screen = Screen(), sound = Sound(), arbiter = Arbiter()
        let recorder = MeetingScreenRecorder(parts: self.parts(screen, arbiter: arbiter, sound: sound))
        var saved = 0
        let observation = recorder.savedRecording.sink { _ in saved += 1 }
        defer { observation.cancel() }
        recorder.start(self.request(sound: .systemAudio, microphone: .init(captureDeviceID: "mic", displayName: "Mic")))
        try await self.show(on: screen, recorder)
        XCTAssertTrue(sound.isRunning)
        await recorder.finishBeforeExit()
        XCTAssertFalse(sound.isRunning)
        XCTAssertEqual(saved, 1)
        XCTAssertEqual(recorder.failure, AppLocalization.text("Some audio may be missing. The original tracks are still available."))
        let folder = try XCTUnwrap(recorder.recoveryFolder)
        XCTAssertTrue(MeetingScreenRecorder.hasMedia(in: folder))
        XCTAssertEqual(arbiter.held, 0)
    }

    func testALostWindowLeavesTheSoundRecordingUntilStop() async throws {
        let screen = Screen(), sound = Sound()
        let recorder = MeetingScreenRecorder(parts: self.parts(screen, sound: sound))
        recorder.start(self.request(sound: .systemAudio))
        try await self.show(on: screen, recorder)
        screen.input?.stop(.windowChanged)
        try await self.wait("the sound to go on alone") { recorder.phase == .audioOnly }
        XCTAssertTrue(sound.isRunning)
        XCTAssertNotNil(recorder.began)
        XCTAssertEqual(recorder.failure, Status.windowChanged.message)
        await recorder.finishBeforeExit()
        XCTAssertEqual(recorder.phase, .idle)
        XCTAssertFalse(sound.isRunning)
        XCTAssertNotNil(recorder.recoveryFolder)
    }

    func testALostWindowWithoutSoundEndsTheRecordingAndKeepsWhatWasSeen() async throws {
        let screen = Screen(), arbiter = Arbiter()
        let recorder = MeetingScreenRecorder(parts: self.parts(screen, arbiter: arbiter))
        var saved = 0
        let observation = recorder.savedRecording.sink { _ in saved += 1 }
        defer { observation.cancel() }
        recorder.start(self.request())
        try await self.show(on: screen, recorder)
        screen.input?.stop(.windowChanged)
        try await self.wait("the recording to end by itself") { recorder.phase == .idle }
        XCTAssertEqual(saved, 1)
        XCTAssertEqual(recorder.failure, Status.windowChanged.message)
        XCTAssertNotNil(recorder.recoveryFolder)
        XCTAssertEqual(arbiter.held, 0)
    }

    func testAMovieThatCannotBeSavedStaysInItsWorkingFolder() async throws {
        let screen = Screen()
        var parts = self.parts(screen)
        parts.save = { _, _, _, _ in throw CocoaError(.fileWriteUnknown) }
        let recorder = MeetingScreenRecorder(parts: parts)
        recorder.start(self.request())
        try await self.show(on: screen, recorder)
        await recorder.finishBeforeExit()
        XCTAssertEqual(recorder.failure, AppLocalization.text("Could not finish the movie. Your original tracks are still available."))
        let folder = try XCTUnwrap(recorder.recoveryFolder)
        XCTAssertTrue(MeetingWindowMovie.isRegular(MeetingWindowMovie.url(in: folder)))
    }

    func testNothingIsRecordedWhenThePreparationIsRefused() async throws {
        let mic = MeetingMicrophoneIdentity(captureDeviceID: "mic", displayName: "Mic")
        let general = AppLocalization.text("Could not start screen recording. Check the selected sources and permissions.")
        func refused(_ expected: String?, request: MeetingScreenRecorder.Request, _ change: (inout MeetingScreenRecorder.Parts) -> Void,
                     line: UInt = #line) async {
            let arbiter = Arbiter()
            var parts = self.parts(arbiter: arbiter)
            change(&parts)
            let recorder = MeetingScreenRecorder(parts: parts)
            recorder.start(request)
            // Without a stop request: the refusal alone has to end the attempt.
            try? await self.wait("the refusal") { recorder.phase == .idle }
            XCTAssertEqual(recorder.failure, expected, line: line)
            XCTAssertNil(recorder.recovery, line: line)
            XCTAssertEqual(arbiter.held, 0, line: line)
            XCTAssertEqual(self.workFolders(), [], line: line)
        }
        await refused(Status.restricted.message, request: self.request()) { $0.allowed = { false } }
        await refused(Status.unavailable.message, request: self.request(microphone: .init(captureDeviceID: "", displayName: ""))) { _ in }
        await refused(Status.restricted.message, request: self.request()) { $0.policy = { .init(requiresEncryptedPersistence: true) } }
        await refused(general, request: self.request(microphone: mic)) { $0.microphoneAccess = { false } }
        await refused(Status.limitReached.message, request: self.request()) { $0.used = { _ in Int64(1) << 50 } }
        await refused(Status.permission.message, request: self.request()) { $0.source = { _ in Screen(refusal: .permission) } }
        let busy = Arbiter()
        busy.refusal = MeetingCoordinatorError.recordingAlreadyActive
        await refused(general, request: self.request()) { $0.arbiter = { busy } }
    }

    func testStopDuringThePreparationRecordsNothingAndIsNoFailure() async throws {
        let arbiter = Arbiter()
        var parts = self.parts(arbiter: arbiter)
        parts.policy = {
            try await Task.sleep(for: .seconds(60))
            return .init()
        }
        let recorder = MeetingScreenRecorder(parts: parts)
        recorder.start(self.request())
        await recorder.finishBeforeExit()
        XCTAssertEqual(recorder.phase, .idle)
        XCTAssertNil(recorder.failure)
        XCTAssertNil(recorder.recovery)
        XCTAssertEqual(arbiter.taken, 0)
        XCTAssertEqual(self.workFolders(), [])
    }

    // MARK: - Page

    func testThePageShowsTheRecordingAndItsStopButtonEndsIt() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let screen = Screen()
        var parts = self.parts(screen)
        parts.save = { _, _, _, _ in throw CocoaError(.fileWriteUnknown) }
        let recorder = MeetingScreenRecorder(parts: parts)
        let host = PichiMeetingUIHost(VStack {
            MeetingScreenResult(recorder: recorder)
            MeetingScreenStopButton(recorder: recorder)
        }, size: NSSize(width: 700, height: 240))
        defer { host.close() }
        func says(_ text: String) -> Bool {
            AccessibilityTree.texts(under: host.view).contains { $0.contains(AppLocalization.text(text)) }
        }
        recorder.start(self.request())
        let preparing = await host.settle(timeout: 3) { says("Preparing screen recording…") || says("Recording screen") }
        XCTAssertTrue(preparing, host.dump())
        try await self.show(on: screen, recorder)
        let recording = await host.settle(timeout: 3) { says("Recording screen") && says("Stop from the menu bar or here.") }
        XCTAssertTrue(recording, host.dump())
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element("meeting.screen.stop", under: host.view)))
        let ended = await host.settle(timeout: 60) { recorder.phase == .idle && says("Show original tracks") }
        XCTAssertTrue(ended, host.dump())
        XCTAssertTrue(says("Could not finish the movie. Your original tracks are still available."), host.dump())
    }

    func testAWindowThatShowsSomethingElseIsHeldUntilTheUserAcceptsIt() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        // The title changed during the countdown already. That refuses nothing.
        let screen = Screen(refusal: .waiting)
        let recorder = MeetingScreenRecorder(parts: self.parts(screen))
        let host = PichiMeetingUIHost(MeetingScreenResult(recorder: recorder), size: NSSize(width: 700, height: 240))
        defer { host.close() }
        func button() -> NSObject? { AccessibilityTree.element("meeting.screen.acceptTitle", under: host.view) }
        recorder.start(self.request())
        try await self.wait("the screen to be asked for pictures") { screen.input != nil }
        screen.refusal = nil
        try await self.show(on: screen, recorder)
        XCTAssertFalse(recorder.onHold)
        screen.refusal = .waiting
        let input = try XCTUnwrap(screen.input)
        try await self.wait("the picture to be held") {
            if let frame = try? self.picture(80) { input.offer(frame, at: CMClockGetTime(CMClockGetHostTimeClock())) }
            return recorder.onHold
        }
        XCTAssertNil(recorder.failure)
        let shown = await host.settle(timeout: 3) { button() != nil }
        XCTAssertTrue(shown, host.dump())
        AccessibilityTree.press(try XCTUnwrap(button()))
        try await self.wait("the hold to end") {
            if let frame = try? self.picture(160) { input.offer(frame, at: CMClockGetTime(CMClockGetHostTimeClock())) }
            return !recorder.onHold
        }
        XCTAssertEqual(recorder.phase, .recording)
        await recorder.finishBeforeExit()
        XCTAssertEqual(recorder.phase, .idle)
    }

    private final class Choice {
        var selected: MeetingVideoWindow?
        var loads = 0
        var areas: [UInt32] = []
    }

    private func picker(_ choice: Choice, _ change: (inout MeetingScreenPanel.Sources) -> Void = { _ in }) -> PichiMeetingUIHost {
        let screen = self.screenTarget()
        let targets = [
            self.target(.display(screen)),
            self.target(.window(startedMicros: 8), id: 4, application: "Demo", title: "Plan"),
            self.target(.application(screen, startedMicros: 8), id: 33, application: "Demo", title: "Demo"),
        ]
        var system = MeetingScreenPanel.Sources()
        system.allowed = { true }
        system.hasAccess = { true }
        system.requestAccess = { false }
        system.choices = { _ in
            choice.loads += 1
            return targets
        }
        system.area = { display in
            choice.areas.append(display)
            return CGRect(x: 10, y: 20, width: 300, height: 200)
        }
        change(&system)
        let selected = Binding(get: { choice.selected }, set: { choice.selected = $0 })
        return PichiMeetingUIHost(MeetingScreenPanel(selected: selected, system: system), size: NSSize(width: 560, height: 520))
    }

    private func choose(_ kind: MeetingScreenPlan.Kind, in host: PichiMeetingUIHost) throws {
        let control = try XCTUnwrap(host.descendants(NSSegmentedControl.self).first, "The kinds of source are a segmented control")
        let cell = try XCTUnwrap(control.cell as? NSSegmentedCell)
        let segments = try XCTUnwrap(cell.accessibilityChildren()).compactMap { $0 as? NSAccessibilityProtocol }
        let segment = try XCTUnwrap(segments.first { $0.accessibilityLabel() == AppLocalization.text(kind.title) })
        _ = segment.accessibilityPerformPress()
    }

    func testEveryKindOfSourceIsChosenOnlyByPressingIt() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        for kind in MeetingScreenPlan.Kind.allCases {
            let choice = Choice()
            let host = self.picker(choice)
            defer { host.close() }
            func row() -> NSObject? { AccessibilityTree.element("meeting.screen.source.0", under: host.view) }
            let listed = await host.settle(timeout: 3) { row() != nil }
            XCTAssertTrue(listed, host.dump())
            if kind != .display {
                try self.choose(kind, in: host)
                await host.settle(timeout: 0.3)
            }
            XCTAssertNil(choice.selected, "Showing the sources chooses none of them")
            AccessibilityTree.press(try XCTUnwrap(row(), host.dump()))
            let chosen = await host.settle(timeout: 3) { choice.selected != nil }
            XCTAssertTrue(chosen, "\(kind)")
            XCTAssertEqual(choice.selected?.screenTarget, kind == .region ? .region : kind.target)
            XCTAssertEqual(choice.areas, kind == .region ? [42] : [])
            if kind == .region { XCTAssertEqual(choice.selected?.sourceRect, CGRect(x: 10, y: 20, width: 300, height: 200)) }
        }
    }

    func testACancelledAreaChoosesNothingAndTheVideoCanBeTurnedOff() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let choice = Choice()
        let earlier = self.target(.window(startedMicros: 8), id: 4, application: "Demo", title: "Plan")
        choice.selected = earlier
        let host = self.picker(choice) { $0.area = { choice.areas.append($0); return nil } }
        defer { host.close() }
        func row() -> NSObject? { AccessibilityTree.element("meeting.screen.source.0", under: host.view) }
        let listed = await host.settle(timeout: 3) { row() != nil }
        XCTAssertTrue(listed, host.dump())
        try self.choose(.region, in: host)
        await host.settle(timeout: 0.3)
        AccessibilityTree.press(try XCTUnwrap(row(), host.dump()))
        let asked = await host.settle(timeout: 3) { choice.areas == [42] }
        XCTAssertTrue(asked)
        await host.settle(timeout: 0.3)
        XCTAssertEqual(choice.selected, earlier, "Escape keeps the choice as it was")
        let off = AccessibilityTree.elements(labelled: AppLocalization.text("Turn off video"), under: host.view)
        AccessibilityTree.press(try XCTUnwrap(off.first, host.dump()))
        let cleared = await host.settle(timeout: 3) { choice.selected == nil }
        XCTAssertTrue(cleared)
    }

    func testThePickerExplainsWhyItHasNoSourcesAndLoadsAgainOnRequest() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        func shows(_ message: String, _ change: (inout MeetingScreenPanel.Sources) -> Void, line: UInt = #line) async {
            let host = self.picker(Choice(), change)
            defer { host.close() }
            let shown = await host.settle(timeout: 3) {
                AccessibilityTree.texts(under: host.view).contains { $0.contains(message) }
            }
            XCTAssertTrue(shown, host.dump(), line: line)
            XCTAssertNil(AccessibilityTree.element("meeting.screen.source.0", under: host.view), line: line)
        }
        await shows(Status.restricted.message) { $0.allowed = { false } }
        await shows(Status.permission.message) { $0.hasAccess = { false } }
        await shows(Status.unavailable.message) { $0.choices = { _ in [] } }
        await shows(Status.profile.message) { $0.choices = { _ in throw Status.profile } }
        await shows(Status.unavailable.message) { $0.choices = { _ in throw CocoaError(.fileReadUnknown) } }

        let choice = Choice()
        let host = self.picker(choice)
        defer { host.close() }
        let loaded = await host.settle(timeout: 3) { AccessibilityTree.element("meeting.screen.source.0", under: host.view) != nil }
        XCTAssertTrue(loaded, host.dump())
        let refresh = AccessibilityTree.elements(labelled: AppLocalization.text("Refresh sources"), under: host.view)
        AccessibilityTree.press(try XCTUnwrap(refresh.first, host.dump()))
        let again = await host.settle(timeout: 3) { choice.loads == 2 }
        XCTAssertTrue(again)
    }
}
#endif
