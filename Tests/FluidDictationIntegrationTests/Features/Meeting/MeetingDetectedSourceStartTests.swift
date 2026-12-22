import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// The detection prompt ("Record this meeting? Zoom") names one call app. Its Start must record
/// that app even when the user saved a different fixed source for manual starts: on 2026-12-09 a
/// saved Google Chrome source recorded a silent Chrome track through a whole native Zoom call.
@MainActor
final class MeetingDetectedSourceStartTests: XCTestCase {
    private let chrome = MeetingApplicationIdentity(bundleIdentifier: "com.google.Chrome", processID: 20, displayName: "Google Chrome")
    private let zoom = MeetingApplicationIdentity(bundleIdentifier: "us.zoom.xos", processID: 100, displayName: "zoom.us")
    private let zoomTarget = MeetingAutoDetector.ResolvedTarget(bundleIdentifier: "us.zoom.xos", pid: 100, windowID: 900)
    private let microphone = MeetingMicrophoneIdentity(captureDeviceID: "mic", coreAudioUID: "mic", displayName: "Microphone")

    /// The preferences of 2026-12-09: Chrome saved as an explicit app-wide source.
    private func savedChromeDefaults() -> MeetingRecordingDefaults {
        var defaults = MeetingRecordingDefaults.unconfigured
        defaults.isConfigured = true
        defaults.mode = .onlineCall
        defaults.applicationAudioScope = .selectedApplication
        defaults.applicationBundleIdentifier = "com.google.Chrome"
        defaults.applicationDisplayName = "Google Chrome"
        defaults.applicationCapturesAllInstances = true
        return defaults
    }

    private func defaultApplication(
        _ defaults: MeetingRecordingDefaults,
        applications: [MeetingApplicationIdentity],
        detected: MeetingAutoDetector.ResolvedTarget?,
        requireDetected: Bool
    ) throws -> MeetingApplicationIdentity {
        try MeetingCaptureSourceCatalog.defaultApplication(
            defaults: defaults,
            applications: applications,
            preferredBundleIdentifier: detected?.bundleIdentifier,
            preferredWindowID: detected?.windowID,
            preferredProcessID: detected?.pid,
            requirePreferredApplication: requireDetected
        )
    }

    // MARK: - Source resolution

    func testDetectedCallAppReplacesTheSavedFixedSource() throws {
        let resolved = try self.defaultApplication(
            self.savedChromeDefaults(), applications: [self.chrome, self.zoom], detected: self.zoomTarget, requireDetected: true)
        XCTAssertEqual(resolved.bundleIdentifier, "us.zoom.xos")
        XCTAssertEqual(resolved.processID, 100)
        XCTAssertEqual(resolved.windowID, 900)
        XCTAssertNotEqual(resolved.capturesAllInstances, true, "Chrome's saved app-wide breadth must not widen the detected process")

        var automatic = self.savedChromeDefaults()
        automatic.applicationBundleIdentifier = nil
        XCTAssertEqual(try self.defaultApplication(
            automatic, applications: [self.chrome, self.zoom], detected: self.zoomTarget, requireDetected: true), resolved)
    }

    func testDetectedCopyOfTheSavedAppRecordsOnlyTheDetectedProcess() throws {
        var other = self.chrome
        other.processID = 21
        let target = MeetingAutoDetector.ResolvedTarget(bundleIdentifier: "com.google.Chrome", pid: 21, windowID: 7)
        let resolved = try self.defaultApplication(
            self.savedChromeDefaults(), applications: [self.chrome, other], detected: target, requireDetected: true)
        XCTAssertEqual(resolved.processID, 21)
        XCTAssertEqual(resolved.windowID, 7)
        XCTAssertNotEqual(resolved.capturesAllInstances, true, "Another Chrome copy can hold a different meeting")
    }

    func testDetectedAppThatQuitFailsInsteadOfRecordingTheSavedSource() {
        var relaunched = self.zoom
        relaunched.processID = 101
        for applications in [[self.chrome], [self.chrome, relaunched]] {
            XCTAssertThrowsError(try self.defaultApplication(
                self.savedChromeDefaults(), applications: applications, detected: self.zoomTarget, requireDetected: true)
            ) { error in
                guard case let .applicationUnavailable(name)? = error as? MeetingCaptureError else {
                    return XCTFail("Expected applicationUnavailable, got \(error)")
                }
                XCTAssertEqual(name, "us.zoom.xos")
            }
        }
    }

    func testStartsWithoutTheDetectionPromptKeepTheSavedSource() throws {
        let defaults = self.savedChromeDefaults()
        let applications = [self.chrome, self.zoom]
        // A detection hint without the prompt's requirement does not override an explicit choice.
        let hinted = try self.defaultApplication(defaults, applications: applications, detected: self.zoomTarget, requireDetected: false)
        XCTAssertEqual(hinted.bundleIdentifier, "com.google.Chrome")
        XCTAssertEqual(hinted.capturesAllInstances, true)
        XCTAssertNil(hinted.windowID, "A detected Zoom window never attaches to the saved Chrome")
        // Menu bar start, even with a Zoom call detected.
        let menuBar = try AppServices.menuBarMeetingConfiguration(
            defaults: defaults,
            target: self.zoomTarget,
            microphones: MeetingMicrophoneCatalogSnapshot(identities: [self.microphone], defaultCoreAudioUID: "mic"),
            applications: applications,
            preferredInputUID: nil
        )
        XCTAssertEqual(menuBar.application?.bundleIdentifier, "com.google.Chrome")
        XCTAssertEqual(menuBar.application?.capturesAllInstances, true)
        // Setup page and source prompt preselection.
        XCTAssertEqual(MeetingRecordingSourceSnapshot.suggestedApplication(
            defaults: defaults, target: self.zoomTarget, foreground: self.zoom, applications: applications
        )?.bundleIdentifier, "com.google.Chrome")
    }

    // MARK: - Detection prompt Start through the coordinator

    func testDetectionPromptStartRecordsTheDetectedCallDespiteASavedSource() async throws {
        let h = try self.makeHarness(defaults: self.savedChromeDefaults(), applications: [self.chrome, self.zoom])
        let episode = try XCTUnwrap(h.confirmZoom())

        try await AppServices.startAutoDetectedRecording(episodeID: episode, detector: h.detector, coordinator: { h.coordinator })

        let session = try XCTUnwrap(h.coordinator.activeSession)
        XCTAssertTrue(h.coordinator.isRecording)
        XCTAssertEqual(session.capturedApplication?.bundleIdentifier, "us.zoom.xos")
        XCTAssertEqual(session.capturedApplication?.processID, 100)
        XCTAssertEqual(session.effectiveApplicationAudioScope, .selectedApplication)
        XCTAssertEqual(h.capture.startedApplications, [self.zoom.bundleIdentifier])
        XCTAssertEqual(session.defaultTitleBase, AppLocalization.format("%@ call", self.zoom.displayName),
                       "The same call has the same name however the recording starts")
        XCTAssertFalse(h.detector.canStart(episodeID: episode), "The recording adopts the prompt's episode")
        XCTAssertEqual(h.settings.meetingRecordingDefaults, self.savedChromeDefaults(), "Detection must not rewrite the saved source")
    }

    func testDetectionPromptStartInSystemAudioScopeRecordsAllComputerAudio() async throws {
        var defaults = self.savedChromeDefaults()
        defaults.applicationAudioScope = .systemAudio
        let h = try self.makeHarness(defaults: defaults, applications: [self.chrome, self.zoom])
        let episode = try XCTUnwrap(h.confirmZoom())

        try await AppServices.startAutoDetectedRecording(episodeID: episode, detector: h.detector, coordinator: { h.coordinator })

        // Computer audio already contains the detected call; detection cannot narrow it.
        let session = try XCTUnwrap(h.coordinator.activeSession)
        XCTAssertNil(session.capturedApplication)
        XCTAssertEqual(session.defaultTitleBase, AppLocalization.text("Meeting"))
        XCTAssertEqual(session.effectiveApplicationAudioScope, .systemAudio)
        let discoveries = await h.catalog.discoveries
        XCTAssertEqual(discoveries, 0, "System scope does not look up applications")
    }

    func testDetectionPromptStartFailsWithoutCaptureWhenTheCallAppQuit() async throws {
        let h = try self.makeHarness(defaults: self.savedChromeDefaults(), applications: [self.chrome])
        let episode = try XCTUnwrap(h.confirmZoom())

        do {
            try await AppServices.startAutoDetectedRecording(episodeID: episode, detector: h.detector, coordinator: { h.coordinator })
            XCTFail("A Zoom prompt must not record the saved Chrome when Zoom is gone")
        } catch let MeetingCaptureError.applicationUnavailable(name) {
            XCTAssertEqual(name, "us.zoom.xos")
        }
        XCTAssertTrue(h.capture.startedApplications.isEmpty)
        XCTAssertFalse(h.coordinator.isRecording)
        XCTAssertTrue(h.detector.canStart(episodeID: episode), "A failed start leaves the episode to the prompt")
    }

    func testUnknownEpisodeDoesNotCreateTheCoordinator() async throws {
        let h = try self.makeHarness(defaults: self.savedChromeDefaults(), applications: [self.chrome, self.zoom])
        var created = false
        do {
            try await AppServices.startAutoDetectedRecording(episodeID: UUID(), detector: h.detector, coordinator: {
                created = true
                return h.coordinator
            })
            XCTFail("An episode the detector does not know cannot start")
        } catch MeetingAutoDetector.StartError.cannotStart {}
        XCTAssertFalse(created)
    }

    // MARK: - Harness

    private func makeHarness(defaults recordingDefaults: MeetingRecordingDefaults, applications: [MeetingApplicationIdentity]) throws -> StartHarness {
        let suite = "MeetingDetectedSourceStart.\(UUID().uuidString)"
        let userDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingDetectedSourceStart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let settings = SettingsStore(defaults: userDefaults, initializeDesktop: false)
        settings.fluidMeetEnabled = true
        settings.selectedSpeechModel = .whisperTiny
        settings.meetingSaveAudio = true
        settings.meetingRecordingDefaults = recordingDefaults
        let catalog = ApplicationCatalog(applications)
        let microphone = self.microphone
        let capture = RecordingCapture()
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: directory),
            capture: capture,
            processing: UnusedProcessing(),
            audioArbiter: FreeArbiter(),
            settings: settings,
            availableApplications: { await catalog.discover() },
            defaultMicrophone: { _ in microphone },
            // Speech is deferred without a model; the retained recording still starts.
            validateRecordingModels: { throw MeetingModelInstaller.InstallError.wrongPackage },
            registeredModelsExistOnDisk: { _ in false }
        )
        self.addTeardownBlock { @MainActor in
            await coordinator.shutdownForTermination()
            try? FileManager.default.removeItem(at: directory)
            userDefaults.removePersistentDomain(forName: suite)
        }
        return StartHarness(settings: settings, catalog: catalog, capture: capture, coordinator: coordinator)
    }
}

@MainActor
private final class StartHarness {
    let settings: SettingsStore
    let catalog: ApplicationCatalog
    let capture: RecordingCapture
    let coordinator: MeetingSessionCoordinator
    let clock = FixedClock()
    let detector: MeetingAutoDetector

    init(settings: SettingsStore, catalog: ApplicationCatalog, capture: RecordingCapture, coordinator: MeetingSessionCoordinator) {
        self.settings = settings
        self.catalog = catalog
        self.capture = capture
        self.coordinator = coordinator
        self.detector = MeetingAutoDetector(
            workspaceEvents: QuietWorkspaceEvents(),
            micActivity: QuietMicActivity(),
            audioProcessActivity: NoAudioProcesses(),
            windowSnapshotProvider: NoWindows(),
            browserTabReader: NoBrowserTabs(),
            activityGate: OpenActivityGate(),
            clock: self.clock,
            isNativeDetectionEnabled: { true },
            isBrowserDetectionEnabled: { false },
            rejectionLogger: { _ in }
        )
        self.detector.onPromptRequested = { [weak self] request in self?.prompts.append(request) }
    }

    private(set) var prompts: [MeetingAutoDetector.PromptRequest] = []

    /// A native Zoom in a call: activated app, meeting window and a coincident microphone edge.
    func confirmZoom() -> UUID? {
        let now = self.clock.now()
        self.detector.handleWorkspaceEvent(.init(kind: .activated, bundleIdentifier: "us.zoom.xos", processID: 100), at: now)
        self.detector.handleWindowSnapshot([.init(processID: 100, windowID: 900, title: "Zoom Meeting", layer: 0)], at: now)
        self.detector.handleMicEdge(.init(isActive: true), at: now)
        return self.prompts.last?.episodeID
    }
}

private actor ApplicationCatalog {
    private let applications: [MeetingApplicationIdentity]
    private(set) var discoveries = 0
    init(_ applications: [MeetingApplicationIdentity]) { self.applications = applications }

    func discover() -> [MeetingApplicationIdentity] {
        self.discoveries += 1
        return self.applications
    }
}

private final class RecordingCapture: MeetingCaptureControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var started: [String] = []
    var startedApplications: [String] { self.lock.withLock { self.started } }

    func preflightPermissions() async throws {}

    func start(
        session _: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory _: URL,
        eventHandler _: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler _: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult {
        self.lock.withLock { self.started.append(configuration.application?.bundleIdentifier ?? "system audio") }
        let timebase = MeetingTimebaseMetadata(
            startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil
        )
        let track = MeetingAudioTrack(
            id: UUID(),
            kind: .microphone,
            sourceIdentifier: "mic",
            sourceDisplayName: "Microphone",
            format: nil,
            timebase: timebase,
            health: .waiting,
            chunks: []
        )
        return MeetingCaptureStartResult(tracks: [track], firstPresentationTime: nil)
    }

    func stop(sessionID _: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        MeetingCaptureStopResult(tracks: [], stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

@MainActor
private final class UnusedProcessing: MeetingProcessingControlling {
    func process(
        session _: MeetingSession,
        sessionDirectory _: URL,
        progress _: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        throw CancellationError()
    }
}

@MainActor
private final class FreeArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { MeetingAudioActivityLease(id: UUID()) }
    func release(_: MeetingAudioActivityLease) async {}
}

@MainActor
private final class FixedClock: MeetingClockProviding {
    func now() -> Date { Date(timeIntervalSince1970: 1_700_000_000) }
}

@MainActor
private final class QuietWorkspaceEvents: WorkspaceEventsProviding {
    var onEvent: ((WorkspaceEvent) -> Void)?
    var frontmostProcessID: Int32? { nil }
    func start(isRegistryApp _: @escaping (String) -> Bool, onBackfill _: @escaping ([WorkspaceEvent]) -> Void) {}
    func stop() {}
}

@MainActor
private final class QuietMicActivity: MicActivitySignalProviding {
    var onEdge: ((MicActivityEdge) -> Void)?
    func start() {}
    func stop() {}
}

@MainActor
private final class NoAudioProcesses: AudioProcessActivityProviding {
    func snapshot() async -> AudioProcessActivitySnapshot {
        AudioProcessActivitySnapshot(processes: [], owners: [], queryState: .valid)
    }
}

@MainActor
private final class NoWindows: WindowSnapshotProviding {
    func snapshot(interestPIDs _: Set<Int32>) async -> [WindowSnapshot] { [] }
    func titles(processID _: Int32) async -> [String] { [] }
}

@MainActor
private final class NoBrowserTabs: BrowserTabReading {
    func frontmostTabURL(bundleIdentifier _: String, processID _: Int32) async -> BrowserTabURL? { nil }
}

@MainActor
private final class OpenActivityGate: DetectionActivityGate {
    var isIdle: Bool { true }
    func preflightPasses() -> Bool { true }
}
