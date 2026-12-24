import CoreMedia
import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import PichiVoiceMobile

/// The recording screen keeps the display on only while it shows live captions. The flow tests run
/// the production coordinator with an invented capture and caption source in a hosted window; the
/// process idle timer is replaced by a recorder, so the simulator's own setting is never touched.
@MainActor
final class MobileRecordingScreenAwakeTests: XCTestCase {
    /// A hosted screen may release after its test returns, so the registry keeps its own record alive.
    private final class IdleTimer {
        private final class Record {
            var disabled = false
            var writes: [Bool] = []
        }
        private let record = Record()
        let registry: MobileScreenAwakeRegistry
        var disabled: Bool { record.disabled }
        var writes: [Bool] { record.writes }

        init() {
            let record = record
            registry = MobileScreenAwakeRegistry(getDisabled: { record.disabled },
                setDisabled: { record.disabled = $0; record.writes.append($0) })
        }
    }

    private static let shown = MobileRecordingScreenAwake.Inputs(isVisible: true, isActive: true, isRecording: true,
        showsTranscript: true, captions: .available)

    func testOnlyAVisibleActiveRecordingThatShowsCaptionsKeepsTheScreenOn() {
        XCTAssertTrue(MobileRecordingScreenAwake.keepsScreenOn(Self.shown))
        var degraded = Self.shown
        degraded.captions = .degraded(reason: "Captions lag behind")
        XCTAssertTrue(MobileRecordingScreenAwake.keepsScreenOn(degraded), "Degraded captions still show text")

        var variants: [(String, MobileRecordingScreenAwake.Inputs)] = []
        var hidden = Self.shown; hidden.isVisible = false; variants.append(("closed screen", hidden))
        var background = Self.shown; background.isActive = false; variants.append(("inactive scene", background))
        var stopped = Self.shown; stopped.isRecording = false; variants.append(("not recording", stopped))
        var concealed = Self.shown; concealed.showsTranscript = false; variants.append(("concealed transcript", concealed))
        var noCaptions = Self.shown
        noCaptions.captions = .unavailable(reason: "Live captions support English only.")
        variants.append(("captions unavailable", noCaptions))
        for (name, inputs) in variants {
            XCTAssertFalse(MobileRecordingScreenAwake.keepsScreenOn(inputs), name)
        }
    }

    func testOwnerRestoresTheSystemValueOnEveryExitAndKeepsAnotherOwnersHold() {
        let timer = IdleTimer()
        let awake = MobileRecordingScreenAwake(registry: timer.registry)
        var inputs = Self.shown
        inputs.captions = .unavailable(reason: "Live captions are loading…")
        awake.update(inputs)
        XCTAssertFalse(timer.disabled, "A recording without captions leaves the idle timer to the system")
        XCTAssertEqual(timer.writes, [])

        inputs.captions = .available
        awake.update(inputs)
        awake.update(inputs)
        XCTAssertTrue(awake.isKeepingScreenOn)
        XCTAssertEqual(timer.writes, [true], "Repeated updates take one hold")

        let exits: [(String, (inout MobileRecordingScreenAwake.Inputs) -> Void)] = [
            ("captions end", { $0.captions = .unavailable(reason: "Live transcription will be retried later.") }),
            ("background", { $0.isActive = false }),
            ("concealment", { $0.showsTranscript = false }),
            ("stop, failure or interruption", { $0.isRecording = false }),
            ("screen closes", { $0.isVisible = false }),
        ]
        for (name, leave) in exits {
            var left = Self.shown
            leave(&left)
            awake.update(left)
            XCTAssertFalse(timer.disabled, name)
            XCTAssertFalse(awake.isKeepingScreenOn, name)
            awake.update(Self.shown)
            XCTAssertTrue(timer.disabled, "Returning to visible captions holds again after \(name)")
        }

        // Restricted mode shares the process idle timer; this owner releases only its own hold.
        let other = timer.registry.acquire()
        var stopped = Self.shown; stopped.isRecording = false
        awake.update(stopped)
        XCTAssertTrue(timer.disabled)
        timer.registry.release(other)
        XCTAssertFalse(timer.disabled)
        XCTAssertEqual(timer.writes.last, false)
    }

    func testRecordingScreenHoldsTheDisplayOnlyWhileTheCoordinatorPublishesCaptions() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic recording window belongs on a task-owned simulator")
        #else
        let fixture = try Fixture()
        addTeardownBlock { await fixture.cleanup() }
        let timer = IdleTimer()
        let host = try RecordingWindow(coordinator: fixture.coordinator, registry: timer.registry)
        defer { host.close() }
        try await settle()
        XCTAssertFalse(timer.disabled)

        _ = try await fixture.coordinator.startRecording(configuration: fixture.configuration)
        XCTAssertTrue(fixture.coordinator.isRecording)
        // A streaming recording listens from its first sample: the wait for the first word is not a missing caption.
        XCTAssertEqual(fixture.coordinator.liveTranscript.availability, .available)
        try await waitUntil { timer.disabled }
        try await fixture.processing.publish("Synthetic live caption")
        try await settle()
        XCTAssertEqual(timer.writes, [true], "The first word changes nothing")

        host.model.showsTranscript = false
        try await waitUntil { !timer.disabled }
        host.model.showsTranscript = true
        try await waitUntil { timer.disabled }
        host.model.scenePhase = .background
        try await waitUntil { !timer.disabled }
        host.model.scenePhase = .active
        try await waitUntil { timer.disabled }

        // The live text ends while audio keeps recording: the screen may sleep again.
        await fixture.capture.emit(.interrupted(kind: .liveTranscriptionDeferred, trackID: nil, detail: "Synthetic"))
        try await waitUntil {
            if case .unavailable = fixture.coordinator.liveTranscript.availability { return true }
            return false
        }
        XCTAssertTrue(fixture.coordinator.isRecording)
        try await waitUntil { !timer.disabled }
        XCTAssertEqual(timer.writes, [true, false, true, false, true, false], "Recording alone must not keep the screen on")

        _ = try await fixture.coordinator.stopAndTranscribe()
        try await settle()
        XCTAssertFalse(timer.disabled)
        XCTAssertEqual(timer.writes, [true, false, true, false, true, false])
        #endif
    }

    func testInterruptedRecordingAndAClosedScreenReturnTheIdleTimerToTheSystem() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic recording window belongs on a task-owned simulator")
        #else
        let fixture = try Fixture()
        addTeardownBlock { await fixture.cleanup() }
        let timer = IdleTimer()
        let host = try RecordingWindow(coordinator: fixture.coordinator, registry: timer.registry)
        defer { host.close() }

        // Start, caption and interruption follow each other within a frame or two. The release must
        // not depend on SwiftUI delivering each onChange action of that burst.
        _ = try await fixture.coordinator.startRecording(configuration: fixture.configuration)
        try await fixture.processing.publish("Synthetic live caption")
        try await waitUntil { timer.disabled }
        await fixture.capture.emit(.interrupted(kind: .captureStoppedUnexpectedly, trackID: nil, detail: "Synthetic"))
        try await waitUntil { !fixture.coordinator.isRecording }
        XCTAssertEqual(fixture.coordinator.liveTranscript.availability, .available,
                       "The capture state alone releases the hold")
        try await waitUntil { !timer.disabled }
        XCTAssertEqual(timer.writes, [true, false])

        // A screen that leaves while captions still run releases on its way out. It has its own idle
        // timer, so a hold left by the first half cannot decide this one.
        let second = try Fixture()
        addTeardownBlock { await second.cleanup() }
        let secondTimer = IdleTimer()
        let secondHost = try RecordingWindow(coordinator: second.coordinator, registry: secondTimer.registry)
        defer { secondHost.close() }
        _ = try await second.coordinator.startRecording(configuration: second.configuration)
        try await second.processing.publish("Synthetic live caption")
        try await waitUntil { secondTimer.disabled }
        secondHost.model.isPresented = false
        try await waitUntil { !secondTimer.disabled }
        XCTAssertTrue(second.coordinator.isRecording)
        XCTAssertEqual(secondTimer.writes, [true, false])
        #endif
    }

    /// Stop and a failed start leave the screen mounted while capture ends, so the capture state
    /// itself must release a hold that captions took.
    func testStopAndAFailedRecordingReleaseAnActiveHold() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic recording window belongs on a task-owned simulator")
        #else
        let fixture = try Fixture()
        addTeardownBlock { await fixture.cleanup() }
        let timer = IdleTimer()
        let host = try RecordingWindow(coordinator: fixture.coordinator, registry: timer.registry)
        defer { host.close() }
        _ = try await fixture.coordinator.startRecording(configuration: fixture.configuration)
        try await fixture.processing.publish("Synthetic live caption")
        try await waitUntil { timer.disabled }
        _ = try await fixture.coordinator.stopAndTranscribe()
        try await waitUntil { !timer.disabled }
        XCTAssertEqual(timer.writes, [true, false])

        // Capture runs and shows captions while the first save of the recording is pending; the
        // start is then cancelled, and the coordinator fails the recording.
        let holdable = HoldableStore()
        let failing = try Fixture(store: { holdable.wrap($0) })
        addTeardownBlock { await failing.cleanup() }
        let failingTimer = IdleTimer()
        let failingHost = try RecordingWindow(coordinator: failing.coordinator, registry: failingTimer.registry)
        defer { failingHost.close() }
        await holdable.store?.holdNextRecordingSave()
        let start = Task { try await failing.coordinator.startRecording(configuration: failing.configuration) }
        try await waitUntil { failing.coordinator.isRecording }
        try await failing.processing.publish("Synthetic live caption")
        try await waitUntil { failingTimer.disabled }
        let deadline = ContinuousClock.now + .seconds(90)
        while await holdable.store?.isHolding != true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let isHolding = await holdable.store?.isHolding == true
        XCTAssertTrue(isHolding, "The recording's first save must be pending when the start is cancelled")
        start.cancel()
        await holdable.store?.releaseHeldSave()
        _ = await start.result
        guard case .failed = failing.coordinator.state else {
            return XCTFail("Expected a failed recording, got \(failing.coordinator.state)")
        }
        try await waitUntil { !failingTimer.disabled }
        XCTAssertEqual(failingTimer.writes, [true, false])
        #endif
    }

    /// The production recording screen inside the root, which maps a concealed session to a hidden
    /// transcript: a hold while captions run, a release when the profile conceals the session and
    /// when capture ends.
    func testMeetingRootHoldsTheDisplayOnlyWhileItShowsCaptions() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic recording window belongs on a task-owned simulator")
        #else
        let original = PrivateProfileStorage.current
        addTeardownBlock { @MainActor in PrivateProfileStorage.select(original) }
        let guest = PrivateProfileSnapshot(id: "guest", context: nil, generation: UUID(),
            rootDirectory: original.legacyRootDirectory, legacyRootDirectory: original.legacyRootDirectory, isReadable: true)
        PrivateProfileStorage.select(guest)
        XCTAssertTrue(PrivateProfileService.shared.isPrivateDataVisible)
        let fixture = try Fixture()
        addTeardownBlock { await fixture.cleanup() }
        let timer = IdleTimer()
        // Mounted after Start, as the combined end-to-end probe does, so the root's own start-up
        // work cannot race this programmatic start.
        _ = try await fixture.coordinator.startRecording(configuration: fixture.configuration)
        let host = try RootWindow(fixture: fixture, registry: timer.registry)
        defer { host.close() }
        XCTAssertTrue(fixture.coordinator.isRecording)
        try await waitUntil { timer.disabled }
        try await fixture.processing.publish("Synthetic live caption")

        // A profile switch conceals the session; the root hides its transcript on its next update.
        PrivateProfileStorage.conceal(generation: UUID())
        try await keepPublishing("Synthetic concealed caption", through: fixture) { !timer.disabled }
        PrivateProfileStorage.select(guest)
        try await keepPublishing("Synthetic caption after concealment", through: fixture) { timer.disabled }

        _ = try await fixture.coordinator.stopAndTranscribe()
        try await waitUntil { !timer.disabled }
        XCTAssertEqual(timer.writes, [true, false, true, false])
        #endif
    }

    /// SwiftUI delivers only a few onChange actions per display frame and never replays a skipped one.
    /// Several changes inside one frame must still leave the hold that matches the final screen.
    func testHoldFollowsTheLatestInputsWhenSeveralChangesShareOneFrame() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic recording window belongs on a task-owned simulator")
        #else
        let fixture = try Fixture()
        addTeardownBlock { await fixture.cleanup() }
        let timer = IdleTimer()
        let host = try RecordingWindow(coordinator: fixture.coordinator, registry: timer.registry)
        defer { host.close() }
        _ = try await fixture.coordinator.startRecording(configuration: fixture.configuration)
        try await fixture.processing.publish("Synthetic live caption")
        try await waitUntil { timer.disabled }

        for round in 1...6 {
            let shown = round.isMultiple(of: 2)
            await changeWithinAFrame([shown, !shown, shown, !shown, shown]) { host.model.showsTranscript = $0 }
            try await settle()
            // The next caption leaves the decision as it is; the hold must still match the screen.
            try await fixture.processing.publish("Synthetic live caption \(round)")
            try await waitUntil { timer.disabled == shown }
        }
        #endif
    }

    /// Each value lands on its own main-loop turn, two milliseconds apart, so most land in one frame.
    private func changeWithinAFrame(_ values: [Bool], _ apply: @escaping @MainActor (Bool) -> Void) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            for (index, value) in values.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(2 * index)) {
                    MainActor.assumeIsolated { apply(value) }
                    if index == values.count - 1 { done.resume() }
                }
            }
        }
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(150)) }

    private func waitUntil(_ condition: @MainActor () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(90)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Condition not reached", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Captions keep coming while a recording runs, and one of them is not enough here: the first update
    /// after the screen appeared may already carry the closed profile. SwiftUI then sees no change of
    /// the decision, and only the next caption moves the hold.
    private func keepPublishing(_ text: String, through fixture: Fixture, until condition: @MainActor () -> Bool,
                                file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            try await fixture.processing.publish(text)
            try await Task.sleep(for: .milliseconds(100))
        } while !condition() && ContinuousClock.now < deadline
        if !condition() { XCTFail("Condition not reached", file: file, line: line) }
    }

    private nonisolated enum SyntheticFailure: Error { case missingPreview }

    private final class Fixture {
        let suite = "MobileRecordingScreenAwakeTests.\(UUID().uuidString)"
        let root: URL
        let defaults: UserDefaults
        let store: any MeetingSessionStoring
        let processing = CaptionProcessing()
        let capture: CaptionCapture
        let coordinator: MeetingSessionCoordinator
        let configuration: MeetingCaptureConfiguration
        let settings: SettingsStore

        init(store makeStore: (MeetingSessionStore) -> any MeetingSessionStoring = { $0 }) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let settings = SettingsStore(defaults: defaults)
            settings.selectedSpeechModel = .parakeetTDTv2
            settings.meetingTranscriptionBackendID = .productionDefault
            let track = MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic-mic",
                sourceDisplayName: "Synthetic microphone", format: nil,
                timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                firstPresentationTime: nil),
                health: .waiting, chunks: [])
            capture = CaptionCapture(track: track)
            self.settings = settings
            let store = makeStore(MeetingSessionStore(rootDirectory: root))
            self.store = store
            coordinator = MeetingSessionCoordinator(store: store,
                capture: capture, processing: processing, audioArbiter: CaptionArbiter(), settings: settings)
            var configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic captions",
                microphone: .init(captureDeviceID: "synthetic-mic", displayName: "Synthetic microphone"))
            configuration.languageCode = "en"
            configuration.audioStorageMode = .memoryOnly
            configuration.transcriptionBackendID = MeetingBackendID.productionDefault.rawValue
            self.configuration = configuration
        }

        func cleanup() async {
            await coordinator.shutdownForTermination()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// Publishes live previews through the coordinator's own memory-audio preview path.
    private final class CaptionProcessing: MeetingProcessingControlling {
        private var preview: (@MainActor @Sendable (MeetingLivePartial?) async throws -> Void)?

        func validateMemoryAudioInput(configuration: MeetingCaptureConfiguration,
                                      backendID: MeetingBackendID) throws -> MeetingBackendDescriptor {
            try XCTUnwrap(MeetingTranscriptionBackendRegistry.makeDefault().descriptor(for: backendID))
        }

        func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL,
                                checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void,
                                preview: @escaping @MainActor @Sendable (MeetingLivePartial?) async throws -> Void) async throws {
            self.preview = preview
        }

        func publish(_ text: String) async throws {
            guard let preview else { throw SyntheticFailure.missingPreview }
            try await preview(MeetingLivePartial(id: UUID(), text: text, start: 0, end: 1))
        }

        func cancelMemoryAudio(sessionID: MeetingSessionID) async { preview = nil }

        func process(session: MeetingSession, sessionDirectory: URL,
                     progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
            var attempt = try XCTUnwrap(session.processingAttempts.last)
            attempt.stage = .completed
            attempt.completedAt = Date()
            return .init(speakers: session.speakers, segments: session.transcriptSegments, attempt: attempt)
        }
    }

    /// Builds the store a failing fixture records into and keeps it for the test.
    private final class HoldableStore {
        private(set) var store: GatedSaveStore?
        func wrap(_ inner: MeetingSessionStore) -> any MeetingSessionStoring {
            let store = GatedSaveStore(inner: inner)
            self.store = store
            return store
        }
    }

    /// Forwards to the real store; can hold the first save of a running recording.
    private actor GatedSaveStore: MeetingSessionStoring {
        private let inner: MeetingSessionStore
        private var holdsRecordingSave = false
        private var held: CheckedContinuation<Void, Never>?
        var isHolding: Bool { held != nil }

        init(inner: MeetingSessionStore) { self.inner = inner }

        func holdNextRecordingSave() { holdsRecordingSave = true }
        func releaseHeldSave() {
            holdsRecordingSave = false
            held?.resume()
            held = nil
        }

        func save(_ session: MeetingSession) async throws {
            if holdsRecordingSave, session.state == .recording {
                holdsRecordingSave = false
                await withCheckedContinuation { held = $0 }
            }
            try await inner.save(session)
        }

        func create(_ session: MeetingSession) async throws { try await inner.create(session) }
        func load(id: MeetingSessionID) async throws -> MeetingSession? { try await inner.load(id: id) }
        func loadExistingSource(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws
            -> (session: MeetingSession, directory: URL)? {
            try await inner.loadExistingSource(id: id, expectedOwnership: expectedOwnership)
        }
        func loadTranscript(id: MeetingSessionID) async throws -> MeetingSession? { try await inner.loadTranscript(id: id) }
        func loadHistory() async throws -> [MeetingSession] { try await inner.loadHistory() }
        func loadAll() async throws -> [MeetingSession] { try await inner.loadAll() }
        func loadRecoverable() async throws -> [MeetingSession] { try await inner.loadRecoverable() }
        func sessionDirectory(for id: MeetingSessionID) async throws -> URL { try await inner.sessionDirectory(for: id) }
        func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? {
            try await inner.existingSessionDirectory(for: id)
        }
        func delete(id: MeetingSessionID) async throws { try await inner.delete(id: id) }
        func delete(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership,
                    validating: @Sendable (MeetingSession) throws -> Void) async throws {
            try await inner.delete(id: id, expectedOwnership: expectedOwnership, validating: validating)
        }
        func deleteAudioFiles(for id: MeetingSessionID) async throws { try await inner.deleteAudioFiles(for: id) }
        func deleteAudioFiles(for id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws {
            try await inner.deleteAudioFiles(for: id, expectedOwnership: expectedOwnership)
        }
    }

    private actor CaptionCapture: MeetingCaptureControlling {
        let track: MeetingAudioTrack
        private var eventHandler: (@Sendable (MeetingCaptureEvent) -> Void)?

        init(track: MeetingAudioTrack) { self.track = track }

        func preflightPermissions() async throws {}

        func start(session: MeetingSession, configuration: MeetingCaptureConfiguration, sessionDirectory: URL,
                   eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
                   liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?) async throws -> MeetingCaptureStartResult {
            self.eventHandler = eventHandler
            return .init(tracks: [track], firstPresentationTime: nil)
        }

        func emit(_ event: MeetingCaptureEvent) { eventHandler?(event) }

        func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
            eventHandler = nil
            return .init(tracks: [track], stoppedAt: Date())
        }

        func shutdownForTermination() async { eventHandler = nil }
    }

    private final class CaptionArbiter: MeetingAudioActivityArbitrating {
        func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { .init(id: UUID()) }
        func release(_ lease: MeetingAudioActivityLease) async {}
    }

    private final class HostModel: ObservableObject {
        @Published var showsTranscript = true
        @Published var isPresented = true
        /// A hosted window has no SwiftUI scene of its own; the app's scene supplies this value.
        @Published var scenePhase: ScenePhase = .active
    }

    /// Stands in for the recording screen inside the root's capture branch.
    private struct RecordingHost: View {
        @ObservedObject var coordinator: MeetingSessionCoordinator
        @ObservedObject var model: HostModel
        let registry: MobileScreenAwakeRegistry

        var body: some View {
            ZStack {
                if model.isPresented {
                    Text(verbatim: "Synthetic recording")
                        .mobileRecordingScreenAwake(coordinator: coordinator, showsTranscript: model.showsTranscript,
                                                    registry: registry)
                }
            }
            .environment(\.scenePhase, model.scenePhase)
        }
    }

    /// The production root in its own window, with the scene phase a hosted window lacks.
    private final class RootWindow {
        let window: UIWindow
        weak var previous: UIWindow?

        init(fixture: Fixture, registry: MobileScreenAwakeRegistry) throws {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive })
            let services = AppServices.shared
            previous = scene.windows.first { $0.isKeyWindow }
            window = UIWindow(windowScene: scene)
            window.windowLevel = .init(rawValue: UIWindow.Level.normal.rawValue + 1)
            window.rootViewController = UIHostingController(rootView: AdaptiveAppTheme(accent: fixture.settings.accentColor) {
                MobileMeetingRoot(coordinator: fixture.coordinator, asr: services.asr, store: fixture.store,
                    privacy: services.transcriptPrivacy, required: services.requiredResources,
                    privacyActivation: services.privacyActivation, screenAwake: registry,
                    microphones: { .init(identities: [], defaultCoreAudioUID: nil) })
                    .environment(\.scenePhase, .active)
            })
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
        }

        func close() {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
    }

    private final class RecordingWindow {
        let window: UIWindow
        let model = HostModel()
        weak var previous: UIWindow?

        init(coordinator: MeetingSessionCoordinator, registry: MobileScreenAwakeRegistry) throws {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive })
            previous = scene.windows.first { $0.isKeyWindow }
            window = UIWindow(windowScene: scene)
            window.windowLevel = .init(rawValue: UIWindow.Level.normal.rawValue + 1)
            window.rootViewController = UIHostingController(rootView: RecordingHost(coordinator: coordinator,
                model: model, registry: registry))
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
        }

        func close() {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
    }
}
