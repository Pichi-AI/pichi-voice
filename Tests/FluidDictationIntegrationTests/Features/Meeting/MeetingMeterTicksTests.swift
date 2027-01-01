import AppKit
import Combine
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import SwiftUI
import XCTest

/// Each track reports its level four times a second for a whole meeting. Publishing every report recomputed the
/// whole window and kept a processor core busy, so a plain tick now reaches only the meters.
@MainActor
final class MeetingMeterTicksTests: XCTestCase {
    private let capture = EmittingCaptureController()
    private let processing = PreviewingProcessingController()
    private let track = MeetingAudioTrack(
        id: UUID(), kind: .microphone, sourceIdentifier: "mic-1", sourceDisplayName: "Mic", format: nil,
        timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil),
        health: .waiting, chunks: []
    )
    private var firstSample = Date()

    func testPlainTicksReachOnlyTheMeters() async throws {
        let coordinator = try await self.startRecording()
        var page = 0, window = 0, levels: [Float] = []
        let observers = [
            coordinator.objectWillChange.sink { page += 1 },
            coordinator.changesOutsideLiveText.sink { window += 1 },
            coordinator.trackLevels.$values.dropFirst().sink { levels.append($0[.microphone] ?? -1) },
        ]
        defer { observers.forEach { $0.cancel() } }

        for tick in 1...19 { self.emit(self.health(atTick: tick)) }
        await self.drain()
        XCTAssertEqual(page, 0, "A level must not recompute the meeting page")
        XCTAssertEqual(window, 0, "A level must not recompute the window")
        XCTAssertEqual(levels, (1...19).map { self.health(atTick: $0).level }, "The meters follow every level")
        XCTAssertEqual(coordinator.trackHealth[.microphone], self.health(atTick: 19), "Readers always find the newest health")

        self.emit(self.health(atTick: 20))
        await self.drain()
        XCTAssertEqual(page, 1, "The session takes a plain tick every five seconds, for recovery after a crash")
        XCTAssertEqual(coordinator.activeSession?.audioTracks.first?.health, self.health(atTick: 20))
    }

    func testAChangedStatusDetailOrLossIsAnnouncedAtOnce() async throws {
        let coordinator = try await self.startRecording()
        var window = 0
        let observer = coordinator.changesOutsideLiveText.sink { window += 1 }
        defer { observer.cancel() }
        var health = self.health(atTick: 1)
        let changes: [(String, (inout MeetingTrackHealth) -> Void)] = [
            ("detail", { $0.detail = "Synthetic detail" }),
            ("loss", { $0.droppedSampleCount += 1 }),
            ("status", { $0.status = .degraded }),
        ]
        for (name, change) in changes {
            window = 0
            change(&health)
            self.emit(health)
            await self.drain()
            XCTAssertGreaterThan(window, 0, name)
            XCTAssertEqual(coordinator.activeSession?.audioTracks.first?.health, health, name)
        }
        guard case .recordingDegraded = coordinator.state else { return XCTFail("\(coordinator.state)") }
    }

    /// On iPhone the file writer and the microphone report the same track, and only the writer counts a loss.
    /// Every other report used to look like a new loss: the whole meeting was saved again until Stop.
    func testOneLossReportedByOneOfTwoSourcesIsSavedAndAnnouncedOnce() async throws {
        var savedMeetings: SnapshotStore?
        let coordinator = try await self.startRecording { inner in
            let store = SnapshotStore(inner: inner)
            savedMeetings = store
            return store
        }
        let store = try XCTUnwrap(savedMeetings)
        let sessionID = try XCTUnwrap(coordinator.activeSession?.id)
        func fromWriter(_ tick: Int) -> MeetingTrackHealth {
            var health = self.health(atTick: tick)
            health.droppedSampleCount = 1
            return health
        }
        func savedLosses() async -> Int {
            await store.snapshots.filter { $0.audioTracks.first?.health.droppedSampleCount == 1 }.count
        }

        self.emit(fromWriter(1))
        await self.drain()
        for _ in 0..<5_000 {
            if await savedLosses() > 0 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let savedAfterLoss = await savedLosses()
        XCTAssertEqual(savedAfterLoss, 1, "The loss itself is stored at once")

        var announced = 0
        let observer = coordinator.$activeSession.dropFirst().sink { _ in announced += 1 }
        for tick in 1...19 {
            self.emit(self.health(atTick: tick))
            self.emit(fromWriter(tick))
            await self.drain()
        }
        observer.cancel()
        XCTAssertEqual(announced, 0, "Plain reports after a loss must not recompute the window")
        XCTAssertEqual(coordinator.activeSession?.audioTracks.first?.health.droppedSampleCount, 1)
        XCTAssertEqual(coordinator.trackHealth[.microphone]?.droppedSampleCount, 1)

        // A title edit waits for every save queued before it.
        _ = try await coordinator.renameSession(sessionID: sessionID, to: "Планёрка")
        let savedBeforeTitle = await store.snapshots.filter {
            $0.audioTracks.first?.health.droppedSampleCount == 1 && $0.displayTitle != "Планёрка"
        }.count
        XCTAssertEqual(savedBeforeTitle, 1, "Plain reports after a loss must not save the meeting again")
    }

    func testWordsInProgressReachOnlyThePageAndTheCaptions() async throws {
        let coordinator = try await self.startRecording()
        var page = 0, window = 0
        let observers = [
            coordinator.objectWillChange.sink { page += 1 },
            coordinator.changesOutsideLiveText.sink { window += 1 },
        ]
        defer { observers.forEach { $0.cancel() } }

        try await self.processing.show("Добрый день")
        XCTAssertEqual(coordinator.liveTranscript.partials[.you]?.text, "Добрый день")
        XCTAssertGreaterThan(page, 0, "The page and the captions observe the coordinator")
        XCTAssertEqual(window, 0, "New words must not recompute the rest of the window")

        _ = try await coordinator.renameSession(sessionID: XCTUnwrap(coordinator.activeSession?.id), to: "Планёрка")
        XCTAssertGreaterThan(window, 0, "Everything else still reaches the window")
    }

    func testTheRecordingPageDrawsEachLevelWithoutRecomputingItself() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let coordinator = try await self.startRecording()
        var draws = 0
        let host = NSHostingView(rootView: RecordingPage(coordinator: coordinator) { draws += 1 })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(self.levels(in: host), ["0%"], "One track, one level")
        draws = 0

        for tick in [3, 7, 12] {
            self.emit(self.health(atTick: tick))
            await self.drain()
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(self.levels(in: host), ["\(tick * 5)%"])
        }
        XCTAssertEqual(draws, 0, "Only the bar may change")
    }

    func testTheRecordingPillDrawsTheNewestLevel() async throws {
        let coordinator = try await self.startRecording()
        func pill() throws -> Data {
            let renderer = ImageRenderer(content: MeetingRecordingPillContent(coordinator: coordinator).frame(width: 200, height: 80))
            return try XCTUnwrap(renderer.cgImage?.dataProvider?.data as Data?)
        }
        let quiet = try pill()
        XCTAssertEqual(try pill(), quiet, "The same level draws the same pill")
        self.emit(self.health(atTick: 19))
        await self.drain()
        XCTAssertNotEqual(try pill(), quiet)
    }

    /// The windows of the pill and the captions are kept after a meeting. Their meter went on drawing four times a
    /// second until the app was closed and kept about a tenth of a processor core busy.
    func testTheMeterDrawsOnlyInAShownWindowWhileRecording() async throws {
        let coordinator = try await self.startRecording()
        func draws(isShown: Bool) async throws -> Int {
            let host = LayoutCountingHost(rootView: MeetingOverlayLevels(coordinator: coordinator, isShown: isShown).frame(width: 88, height: 36))
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 88, height: 36), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.contentView = nil; window.close() }
            try await Task.sleep(for: .milliseconds(400))
            host.layouts = 0
            try await Task.sleep(for: .milliseconds(1_500))
            return host.layouts
        }
        let shown = try await draws(isShown: true)
        XCTAssertGreaterThanOrEqual(shown, 3, "The meter follows the voice while its window is open")
        let hidden = try await draws(isShown: false)
        XCTAssertEqual(hidden, 0, "A hidden window does no work")

        XCTAssertTrue(MeetingOverlayLevels.isLive(isShown: true, state: coordinator.state, isPaused: false))
        XCTAssertFalse(MeetingOverlayLevels.isLive(isShown: true, state: coordinator.state, isPaused: true))
        for state in [MeetingCoordinatorState.idle, .completed(UUID())] {
            XCTAssertFalse(MeetingOverlayLevels.isLive(isShown: true, state: state, isPaused: false), "\(state)")
        }
    }

    /// The closed captions stay in memory. They went on laying out the whole text for every new word.
    func testTheClosedCaptionsWaitAndTheOpenOnesShowTheNewWords() async throws {
        let profile = try PichiMeetingGuestProfile()
        let meetingsEnabled = SettingsStore.shared.fluidMeetEnabled
        let frame = PichiDefaultsSnapshot(.standard, keys: ["NSWindow Frame MeetingFloatingCaptions"])
        let captions = MeetingFloatingCaptionsController.shared
        self.addTeardownBlock { @MainActor in
            captions.deactivate()
            SettingsStore.shared.fluidMeetEnabled = meetingsEnabled
            frame.restore()
            profile.restore()
        }
        SettingsStore.shared.fluidMeetEnabled = true
        captions.deactivate()
        let coordinator = try await self.startRecording()
        let screen = NSRect(x: 0, y: 0, width: 1200, height: 800)
        func open() { captions.show(coordinator: coordinator, anchor: .init(centerX: 600, bottomY: 60), screenVisible: screen, from: nil) }
        open()
        let window = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0.frame == captions.visibleFrame })
        func list(_ view: NSView?) -> NSScrollView? {
            guard let view else { return nil }
            return view as? NSScrollView ?? view.subviews.lazy.compactMap { list($0) }.first
        }
        func textHeight() -> CGFloat {
            window.contentView?.layoutSubtreeIfNeeded()
            return list(window.contentView)?.documentView?.frame.height ?? 0
        }
        func settledHeight(above height: CGFloat) async throws -> CGFloat {
            for _ in 0..<80 where textHeight() <= height { try await Task.sleep(for: .milliseconds(25)) }
            try await Task.sleep(for: .milliseconds(300))
            return textHeight()
        }
        let long = Array(repeating: "Добрый день всем, начинаем.", count: 120).joined(separator: " ")
        try await self.processing.show(long)
        let first = try await settledHeight(above: window.frame.height)
        XCTAssertGreaterThan(first, window.frame.height, "The open window shows the words")
        let scroll = try XCTUnwrap(list(window.contentView))

        captions.hide()
        // Words that come together with the closing are still laid out once.
        try await Task.sleep(for: .milliseconds(300))
        try await self.processing.show(long + " " + long)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(textHeight(), first, accuracy: 1, "The closed window lays out nothing new")

        open()
        XCTAssertEqual(window.frame, captions.visibleFrame, "It is the same window")
        let second = try await settledHeight(above: first + 1)
        XCTAssertGreaterThan(second, first * 1.5, "Opened again, it shows every word")
        XCTAssertTrue(list(window.contentView) === scroll, "The list stays, and with it the place the user was reading")
    }

    /// The page already said why no words come; the floating window kept saying "Listening…".
    func testTheFloatingCaptionsSayWhyTranscriptionWaits() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let coordinator = try await self.startRecording()
        let host = NSHostingView(rootView: MeetingFloatingCaptionsContent(coordinator: coordinator).frame(width: 400, height: 480))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 480), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        let notice = "meeting.captions.availability"
        XCTAssertNil(coordinator.liveTranscript.availabilityNotice)
        XCTAssertNil(AccessibilityTree.element(notice, under: host), "Working captions carry no warning")

        self.capture.emit(.interrupted(kind: .liveTranscriptionDeferred, trackID: nil, detail: "Synthetic"))
        await self.drain()
        XCTAssertNotNil(coordinator.liveTranscript.availabilityNotice)
        for _ in 0..<40 where AccessibilityTree.element(notice, under: host) == nil {
            try await Task.sleep(for: .milliseconds(25))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertNotNil(AccessibilityTree.element(notice, under: host))
    }

    /// The menu used to count the recording time only because every tick rebuilt it.
    func testTheOpenMenuCountsTheRecordingTime() async throws {
        let meetingsEnabled = SettingsStore.shared.fluidMeetEnabled
        defer { SettingsStore.shared.fluidMeetEnabled = meetingsEnabled }
        SettingsStore.shared.fluidMeetEnabled = true
        let coordinator = try await self.startRecording()
        let manager = MenuBarManager()
        let menu = try XCTUnwrap(manager.menuForTesting)
        manager.configure(meetingCoordinator: coordinator)
        await self.drain()
        manager.menuWillOpen(menu)
        func times() -> [String] { menu.items.filter { !$0.isHidden }.map(\.title).filter { $0.range(of: #"\d:\d\d$"#, options: .regularExpression) != nil } }
        let opened = times()
        XCTAssertEqual(opened.count, 1, "\(menu.items.map(\.title))")
        for _ in 0..<40 where times() == opened { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotEqual(times(), opened, "The time must count on while the menu is open")

        manager.menuDidClose(menu)
        let closed = times()
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertEqual(times(), closed, "A closed menu does no work")
    }

    private func startRecording(
        wrapping store: (MeetingSessionStore) -> any MeetingSessionStoring = { $0 }
    ) async throws -> MeetingSessionCoordinator {
        let suite = "MeetingMeterTicksTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(SettingsStore.SpeechModel.whisperTiny.rawValue, forKey: SettingsStore.Keys.selectedSpeechModel)
        defaults.set(MeetingBackendID.productionDefault.rawValue, forKey: SettingsStore.Keys.meetingTranscriptionBackendID)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        self.firstSample = Date()
        var track = self.track
        track.health = self.health(atTick: 0)
        self.capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(
            store: store(MeetingSessionStore(rootDirectory: directory)), capture: self.capture, processing: self.processing,
            audioArbiter: StubArbiter(), settings: SettingsStore(defaults: defaults, initializeDesktop: false)
        )
        self.addTeardownBlock { @MainActor in
            await coordinator.shutdownForTermination()
            try? FileManager.default.removeItem(at: directory)
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        var configuration = MeetingCaptureConfiguration(
            mode: .inRoom, title: "Synthetic", microphone: .init(captureDeviceID: "mic-1", displayName: "Mic")
        )
        configuration.audioStorageMode = .memoryOnly
        _ = try await coordinator.startRecording(configuration: configuration)
        XCTAssertEqual(coordinator.activeSession?.audioTracks.first?.health, track.health)
        return coordinator
    }

    /// Ticks come four times a second and differ only in what a meter shows.
    private func health(atTick tick: Int) -> MeetingTrackHealth {
        var health = MeetingTrackHealth.waiting
        health.status = .healthy
        health.lastSampleAt = self.firstSample.addingTimeInterval(Double(tick) / 4)
        health.lastPresentationTime = .init(value: Int64(tick), timescale: 4)
        health.silentForSeconds = Double(tick) / 4
        health.level = Float(tick) / 20
        return health
    }

    private func emit(_ health: MeetingTrackHealth) {
        self.capture.emit(.trackHealth(trackID: self.track.id, health: health))
    }

    private func drain() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    /// The level each bar tells assistive apps, which is also the part of the bar that is filled.
    private func levels(in view: NSView) -> [String] {
        AccessibilityTree.values(ofElementsWhoseNameEndsWith: " level", under: view)
    }
}

/// Counts how often SwiftUI draws its page again.
final class LayoutCountingHost<Content: View>: NSHostingView<Content> {
    var layouts = 0

    override func layout() {
        self.layouts += 1
        super.layout()
    }
}

/// The production recording page the way the window shows it: recomputed whenever the coordinator changes.
private struct RecordingPage: View {
    @ObservedObject var coordinator: MeetingSessionCoordinator
    let notes = MeetingNotesModel { _, _ in throw CancellationError() }
    let drawn: () -> Void

    var body: some View {
        let _ = self.drawn()
        if let session = self.coordinator.activeSession {
            MeetingRecordingCanvas(session: session, trackHealth: self.coordinator.trackHealth, liveTranscript: .empty, isStopping: false,
                                   notes: self.notes, onStop: {})
                .environment(\.meetingTrackLevels, self.coordinator.trackLevels)
        }
    }
}

/// The disk store, with a record of every save.
private actor SnapshotStore: MeetingSessionStoring {
    private let inner: MeetingSessionStore
    private(set) var snapshots: [MeetingSession] = []

    init(inner: MeetingSessionStore) { self.inner = inner }

    func save(_ session: MeetingSession) async throws {
        try await self.inner.save(session)
        self.snapshots.append(session)
    }

    func create(_ session: MeetingSession) async throws { try await self.inner.create(session) }
    func load(id: MeetingSessionID) async throws -> MeetingSession? { try await self.inner.load(id: id) }
    func loadAll() async throws -> [MeetingSession] { try await self.inner.loadAll() }
    func loadRecoverable() async throws -> [MeetingSession] { try await self.inner.loadRecoverable() }
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL { try await self.inner.sessionDirectory(for: id) }
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? { try await self.inner.existingSessionDirectory(for: id) }
    func delete(id: MeetingSessionID) async throws { try await self.inner.delete(id: id) }
    func deleteAudioFiles(for id: MeetingSessionID) async throws { try await self.inner.deleteAudioFiles(for: id) }
}

private final class EmittingCaptureController: MeetingCaptureControlling, @unchecked Sendable {
    var startResult = MeetingCaptureStartResult(tracks: [], firstPresentationTime: nil)
    private var eventHandler: (@Sendable (MeetingCaptureEvent) -> Void)?

    func emit(_ event: MeetingCaptureEvent) { self.eventHandler?(event) }
    func preflightPermissions() async throws {}

    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult {
        self.eventHandler = eventHandler
        return self.startResult
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        MeetingCaptureStopResult(tracks: self.startResult.tracks, stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

/// Publishes words in progress through the coordinator's own preview.
@MainActor
private final class PreviewingProcessingController: MeetingProcessingControlling {
    private var preview: (@MainActor @Sendable (MeetingLivePartial?) async throws -> Void)?

    func show(_ text: String) async throws {
        let preview = try XCTUnwrap(self.preview)
        try await preview(MeetingLivePartial(id: UUID(), text: text, start: 0, end: 1))
    }

    func validateMemoryAudioInput(configuration: MeetingCaptureConfiguration, backendID: MeetingBackendID) throws -> MeetingBackendDescriptor {
        guard let descriptor = MeetingTranscriptionBackendRegistry.makeDefault().descriptor(for: backendID) else {
            throw MeetingBackendError.unknownBackend(backendID)
        }
        return descriptor
    }

    func prepareMemoryAudio(
        session: MeetingSession, sessionDirectory: URL,
        checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void,
        preview: @escaping @MainActor @Sendable (MeetingLivePartial?) async throws -> Void
    ) async throws {
        self.preview = preview
    }

    func cancelMemoryAudio(sessionID: MeetingSessionID) async { self.preview = nil }

    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        throw CancellationError()
    }
}

@MainActor
private final class StubArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { MeetingAudioActivityLease(id: UUID()) }
    func release(_ lease: MeetingAudioActivityLease) async {}
}
