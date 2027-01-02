import AVFoundation
import CryptoKit
import SwiftUI
import UIKit
import XCTest
@testable import PichiVoiceMobile

/// The screen Pichi shows while it answers a link of another app, and the list of recordings
/// that is not read behind it. Synthetic recordings only.
@MainActor
final class MobileLinkScreenTests: XCTestCase {
    #if targetEnvironment(simulator)
    /// The hosted app can be waiting for account restoration. These windows own a synthetic
    /// guest and must not depend on a preceding test having opened the shared profile.
    private func prepareWindowProfile() throws {
        _ = AppServices.shared
        let previous = PrivateProfileStorage.current
        let admitted = PrivateProfileStorage.acceptsNewWork
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LinkProfile-\(UUID())")
        let guest = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
        PrivateProfileStorage.select(guest)
        addTeardownBlock {
            PrivateProfileStorage.select(previous)
            if !admitted { PrivateProfileStorage.closeAdmission() }
            try? FileManager.default.removeItem(at: root)
        }
    }
    #endif

    func testTheLinkScreenSaysWhatIsDoneInBothLanguagesAndAppearances() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic window belongs on a task-owned simulator")
        #else
        XCTAssertEqual(AppLocalization.text("localAPI.link.starting", language: .russian, bundle: .main), "Начинаю запись")
        XCTAssertEqual(AppLocalization.text("localAPI.link.stopping", language: .russian, bundle: .main), "Завершаю запись")
        let chosen = PichiInterfaceLanguage.stored(in: .standard)
        defer { chosen.persist(in: .standard) }
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        for language in [PichiInterfaceLanguage.russian, .english] {
            language.persist(in: .standard)
            for phase in [MobileLinkPhase.starting, .stopping] {
                for style in [UIUserInterfaceStyle.light, .dark] {
                    let window = try ScreenWindow(phase: phase, style: style)
                    defer { window.close() }
                    try await Task.sleep(for: .milliseconds(200))
                    let image = window.image()
                    let name = "link-screen-\(device)-\(language.languageCode)-"
                        + "\(phase == .starting ? "starting" : "stopping")-\(style == .dark ? "dark" : "light")"
                    let attachment = XCTAttachment(image: image)
                    attachment.name = name
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
        }
        #endif
    }

    /// Reading a hundred recordings takes the time and the store that the start of a new one needs.
    func testTheListOfRecordingsIsNotReadWhileALinkIsAnswered() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic window belongs on a task-owned simulator")
        #else
        try prepareWindowProfile()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MobileLinkScreen-\(UUID())")
        let suite = root.lastPathComponent
        let settings = SettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let store = CountingStore(inner: MeetingSessionStore(rootDirectory: root))
        let services = AppServices.shared
        let coordinator = MeetingSessionCoordinator(store: store, capture: IOSMeetingCaptureEngine(),
            processing: services.meetingProcessingPipeline, audioArbiter: services.meetingAudioActivityArbiter,
            settings: settings)
        let model = LinkModel()
        let window = try RootWindow(coordinator: coordinator, store: store, model: model)
        defer {
            window.close()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try await Task.sleep(for: .milliseconds(600))
        var reads = await store.historyReads
        XCTAssertEqual(reads, 0)

        // The person stayed in Pichi: the list is read once.
        model.answersLink = false
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while await store.historyReads == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        reads = await store.historyReads
        XCTAssertGreaterThan(reads, 0)
        await coordinator.shutdownForTermination()
        #endif
    }

    func testReturningFromALinkDuringRecoveryKeepsTheFirstPageAndReadsTheCatalogOnce() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic window belongs on a task-owned simulator")
        #else
        try prepareWindowProfile()
        let fixture = try MobileKioskRecordingTests.Fixture()
        addTeardownBlock { await fixture.cleanup() }
        // The guest store offers a preview only when there are more rows than fit on it.
        for index in 1...16 { _ = try await saveCompletedRecording(index, in: fixture) }
        try await saveUnfinishedRecording(in: fixture.store)
        let gate = AsyncStream.makeStream(of: Void.self)
        defer { gate.continuation.finish() }
        let store = CountingStore(inner: fixture.store, firstPage: gate.stream)
        let model = LinkModel()
        model.answersLink = false
        let window = try RootWindow(coordinator: fixture.coordinator, store: store, model: model)
        defer { window.close() }
        try await until("The window has observed recovery") { model.shownState != nil }
        try await until("The first page is in flight") { await store.pageLimits.count == 1 }
        model.answersLink = true
        try await until("The link covers the mounted list") { model.shown }
        model.answersLink = false
        try await until("The same window returns to the list") { !model.shown }
        gate.continuation.finish()
        try await until("The recovery offer opens after the complete read") { window.openPages == 1 }
        XCTAssertEqual(model.microphoneReads, 0, "Recovery should not enumerate input devices")
        let limits = await store.pageLimits
        let pageSize = await store.pageSize
        let reads = await store.historyReads
        XCTAssertEqual(limits, [16])
        XCTAssertEqual(pageSize, 16)
        XCTAssertEqual(reads, 1)
        #endif
    }

    #if targetEnvironment(simulator)
    private func saveCompletedRecording(_ index: Int, in fixture: MobileKioskRecordingTests.Fixture) async throws -> MeetingSessionID {
        let start = Date(timeIntervalSince1970: 1_700_000_000 - Double(index))
        var row = MeetingSession(
            configuration: fixture.configuration,
            startedAt: start,
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
        row.audioTracks = [MeetingAudioTrack(
            id: UUID(),
            kind: .microphone,
            sourceIdentifier: "synthetic-kiosk-input",
            sourceDisplayName: "Synthetic input",
            format: nil,
            timebase: row.timebase,
            health: .waiting,
            chunks: []
        )]
        row.state = .completed
        row.endedAt = start.addingTimeInterval(1)
        try await fixture.store.create(row)
        return row.id
    }
    #endif

    func testDeletionBehindALinkStillInvalidatesTheBlockedCatalogOnReturn() async throws {
        try await self.checkDeletionBehindLink(active: true)
    }

    func testDeletingAnOlderRecordingBehindALinkRefreshesTheListWithoutAStateChange() async throws {
        try await self.checkDeletionBehindLink(active: false)
    }

    private func checkDeletionBehindLink(active: Bool) async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic window belongs on a task-owned simulator")
        #else
        try prepareWindowProfile()
        let fixture = try MobileKioskRecordingTests.Fixture()
        addTeardownBlock { await fixture.cleanup() }
        let deleted: MeetingSessionID
        if active {
            try await saveUnfinishedRecording(in: fixture.store)
            await fixture.coordinator.ensureRestored()
            deleted = try XCTUnwrap(fixture.coordinator.activeSession?.id)
        } else {
            deleted = try await saveCompletedRecording(1, in: fixture)
            await fixture.coordinator.ensureRestored()
            XCTAssertEqual(fixture.coordinator.state, .idle)
        }
        let gate = AsyncStream.makeStream(of: Void.self)
        defer { gate.continuation.finish() }
        let store = CountingStore(inner: fixture.store, firstCatalog: gate.stream)
        let model = LinkModel()
        model.answersLink = false
        let window = try RootWindow(coordinator: fixture.coordinator, store: store, model: model)
        defer { window.close() }
        try await until("The old catalog is waiting to return") { await store.lastRead?.id == deleted }
        model.answersLink = true
        try await until("The link covers the mounted list") { model.shown }
        let revision = fixture.coordinator.retentionSweepRevision
        try await fixture.coordinator.deleteSession(id: deleted)
        XCTAssertNotEqual(fixture.coordinator.retentionSweepRevision, revision)
        if active {
            try await until("The covered window observes the deletion") { model.shownState == .idle }
        } else {
            XCTAssertEqual(fixture.coordinator.state, .idle)
        }
        model.answersLink = false
        try await until("The list is visible again") { !model.shown }
        gate.continuation.finish()
        try await until("A fresh catalog excludes the deleted meeting") { await store.lastRead == nil }
        let reads = await store.historyReads
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(window.openPages, 0)
        #endif
    }

    func testHistoryRefreshDistinguishesProcessingProgressFromASavedResult() {
        let id = UUID()
        let progress = MeetingCoordinatorState.processing(id, .transcribing)
        let finishing = MeetingCoordinatorState.processing(id, .completed)
        let failure = MeetingSessionFailure(
            id: UUID(),
            occurredAt: Date(),
            domain: .persistence,
            code: "synthetic",
            message: "Synthetic save failure",
            recoverable: true
        )
        XCTAssertFalse(MobileMeetingRoot.reloadsHistory(from: .recording(id), to: .stopping(id)))
        XCTAssertTrue(MobileMeetingRoot.reloadsHistory(from: .stopping(id), to: .processing(id, .pending)))
        // SwiftUI can see several stages together, including a different recording resuming.
        XCTAssertTrue(MobileMeetingRoot.reloadsHistory(from: .recordingDegraded(id), to: progress))
        XCTAssertTrue(MobileMeetingRoot.reloadsHistory(from: .processing(UUID(), .finalizing), to: progress))
        XCTAssertFalse(MobileMeetingRoot.reloadsHistory(from: .processing(id, .pending), to: progress))
        XCTAssertFalse(MobileMeetingRoot.reloadsHistory(from: progress, to: finishing))
        XCTAssertTrue(MobileMeetingRoot.reloadsHistory(from: finishing, to: .completed(id)))
        XCTAssertTrue(MobileMeetingRoot.reloadsHistory(from: finishing, to: .failed(id, failure)))
        XCTAssertTrue(MobileMeetingRoot.reloadsHistory(from: .stopping(id), to: .interrupted(id)))
    }

    func testStopReadsHistoryAtProcessingAndCompletionWithoutCompetingWithTheLiveTail() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic window belongs on a task-owned simulator")
        #else
        try prepareWindowProfile()
        let fixture = try MobileKioskRecordingTests.Fixture(streams: true)
        addTeardownBlock { await fixture.cleanup() }
        let recording = try await fixture.coordinator.startRecording(configuration: fixture.configuration)
        let store = CountingStore(inner: fixture.store)
        let model = LinkModel()
        model.answersLink = false
        let window = try RootWindow(coordinator: fixture.coordinator, store: store, model: model)
        defer { window.close() }
        try await until("The window has loaded the recording") { await store.lastRead?.id == recording.id }
        let beforeStop = await store.historyReads

        // Hold each side of the handoff so the window observes Stop even on a fast simulator.
        let tail = AsyncStream.makeStream(of: Void.self)
        await fixture.capture.onStop { _ in for await _ in tail.stream {} }
        fixture.processing.hold = true
        defer {
            tail.continuation.finish()
            fixture.processing.finish()
        }
        let stopped = Task { try await fixture.coordinator.stopAndTranscribe() }
        try await until("The recording screen shows Stop") { model.shownState == .stopping(recording.id) }
        tail.continuation.finish()
        try await until("The list receives the processing recording") { await store.lastRead?.state == .processing }
        let reads = await store.historyReads
        XCTAssertEqual(reads, beforeStop + 1)
        fixture.processing.finish()
        let result = try await stopped.value
        try await until("History gets the saved result") { await store.lastRead?.state == .completed }
        let transcriptReads = await store.transcriptReads
        XCTAssertEqual(transcriptReads, 0, "Stop already has the complete transcript")
        let finalReads = await store.historyReads
        XCTAssertEqual(finalReads, beforeStop + 2)
        let saved = await store.lastRead
        XCTAssertEqual(saved?.id, recording.id)
        XCTAssertEqual(saved?.transcriptSegments.map(\.text), [MobileKioskRecordingTests.Fixture.secret])
        XCTAssertEqual(saved?.processingAttempts.last?.id, result.processingAttempts.last?.id)
        #endif
    }

    /// The page of a recording Pichi could not finish opens by itself once. A link answered later
    /// reads the list again and leaves the person where they were.
    func testALinkDoesNotReopenThePageOfAnUnfinishedRecording() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic window belongs on a task-owned simulator")
        #else
        try prepareWindowProfile()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MobileLinkScreen-\(UUID())")
        let suite = root.lastPathComponent
        let settings = SettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let store = CountingStore(inner: MeetingSessionStore(rootDirectory: root))
        try await saveUnfinishedRecording(in: store)
        let services = AppServices.shared
        let coordinator = MeetingSessionCoordinator(store: store, capture: IOSMeetingCaptureEngine(),
            processing: services.meetingProcessingPipeline, audioArbiter: services.meetingAudioActivityArbiter,
            settings: settings)
        let model = LinkModel()
        model.answersLink = false
        let window = try RootWindow(coordinator: coordinator, store: store, model: model)
        defer {
            window.close()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try await until("The unfinished recording opens after the launch") { window.openPages == 1 }
        window.goBack()
        try await until("The person goes back to the list") { window.openPages == 0 }

        let reads = await store.historyReads
        // The page has to see the link before it ends: on a loaded computer both changes can arrive as one.
        model.answersLink = true
        try await until("The page notices the link") { model.shown }
        model.answersLink = false
        try await until("The list is read again after the link") { await store.historyReads > reads }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(window.openPages, 0, "The link must not take the person from the list")
        XCTAssertEqual(model.microphoneReads, 0, "Returning to the list should not change the audio session")
        await coordinator.shutdownForTermination()
        #endif
    }

    #if targetEnvironment(simulator)
    func testMicrophonePickerFollowsTheVisiblePageAndLatestDevice() async throws {
        try prepareWindowProfile()
        let picker = PickerModel()
        let window = try Window(PickerPage(model: picker))
        defer { picker.finishFirst(); window.close() }
        try await until("The recording page requests its inputs") { picker.reads == 1 && picker.waiting != nil }
        picker.post(.categoryChange)
        picker.post(.newDeviceAvailable)
        try await until("The headset arrives before the original request returns") { picker.uid == "input-2" }
        picker.finishFirst()
        try await until("The outdated request returns") { picker.finishedFirst }
        XCTAssertEqual(picker.uid, "input-2")
        picker.post(.oldDeviceUnavailable)
        try await until("Unplugging the headset refreshes the picker") { picker.uid == "input-3" }
        picker.covered = true
        try await until("The link covers the page") { picker.shownCover }
        picker.post(.newDeviceAvailable)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(picker.reads, 3)
        picker.covered = false
        try await until("The link returns to the same settings page") { picker.uid == "input-4" }
        picker.page = nil
        try await until("Recordings hides the saved settings path") { picker.shownPage == nil }
        picker.post(.oldDeviceUnavailable)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(picker.reads, 4)
        picker.page = .participants
        try await until("Voice enrollment receives a fresh snapshot") { picker.uid == "input-5" }
        picker.phase = .background
        try await until("The scene is in the background") { picker.shownPhase == .background }
        picker.post(.newDeviceAvailable)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(picker.reads, 5)
        picker.phase = .active
        try await until("Returning to Settings refreshes the inputs") { picker.uid == "input-6" }
        XCTAssertEqual(picker.reads, 6)

        let lease = try picker.asr.acquireExclusiveActivity(.meeting)
        picker.post(.oldDeviceUnavailable)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(picker.reads, 6, "Voice enrollment has exclusive use of the input")
        picker.asr.releaseExclusiveActivity(lease)
        try await until("The picker refreshes once after enrollment releases the input") { picker.uid == "input-7" }
    }

    @MainActor private final class PickerModel: ObservableObject {
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        @Published var page: MobileSettingsDestination? = .recording
        @Published var covered = false
        @Published var phase = ScenePhase.active
        @Published var snapshot = MeetingMicrophoneCatalogSnapshot(identities: [], defaultCoreAudioUID: nil)
        var shownPage: MobileSettingsDestination?
        var shownCover = false
        var shownPhase = ScenePhase.active
        var reads = 0
        var finishedFirst = false
        var waiting: CheckedContinuation<Void, Never>?
        var uid: String? { snapshot.identities.first?.captureDeviceID }

        func read() async -> MeetingMicrophoneCatalogSnapshot {
            reads += 1
            let id = "input-\(reads)"
            if reads == 1 {
                // Input enumeration can ignore cancellation and deliver an old snapshot.
                await withCheckedContinuation { waiting = $0 }
                finishedFirst = true
            }
            let input = MeetingMicrophoneIdentity(captureDeviceID: id, coreAudioUID: id, displayName: id)
            return .init(identities: [input], defaultCoreAudioUID: id)
        }

        func finishFirst() {
            waiting?.resume()
            waiting = nil
        }

        func post(_ reason: AVAudioSession.RouteChangeReason) {
            NotificationCenter.default.post(
                name: AVAudioSession.routeChangeNotification,
                object: nil,
                userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue]
            )
        }
    }

    private struct PickerPage: View {
        @ObservedObject var model: PickerModel

        var body: some View {
            MobileRecordingSettings(microphones: model.snapshot.identities)
                .modifier(MobileMicrophoneDiscovery(
                    page: model.page,
                    asr: model.asr,
                    microphones: { [model] in await model.read() },
                    snapshot: $model.snapshot,
                    report: { XCTFail(String(describing: $0)) }
                ))
                .environment(\.mobileLinkAnswering, model.covered)
                .environment(\.scenePhase, model.phase)
                .onChange(of: model.page, initial: true) { _, page in model.shownPage = page }
                .onChange(of: model.covered, initial: true) { _, covered in model.shownCover = covered }
                .onChange(of: model.phase, initial: true) { _, phase in model.shownPhase = phase }
        }
    }
    #endif

    private func until(_ what: String, _ condition: () async -> Bool) async throws {
        // The offer of an unfinished recording alone may wait 15 seconds for the launch.
        let deadline = ContinuousClock.now.advanced(by: .seconds(40))
        while await !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out: \(what)")
                throw XCTestError(.timeoutWhileWaiting)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// One second of silence whose transcription did not finish.
    private func saveUnfinishedRecording(in store: any MeetingSessionStoring) async throws {
        var session = MeetingSession(configuration: .init(mode: .inRoom, title: "Synthetic unfinished visit",
            microphone: .init(captureDeviceID: "synthetic-input", displayName: "Synthetic input"),
            audioStorageMode: .retainedFiles, speakerLabelsEnabled: false),
            startedAt: Date(timeIntervalSinceNow: -60), timebase: .init(startedHostTime: 0,
            machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        let sound = FileManager.default.temporaryDirectory.appendingPathComponent("\(session.id).caf")
        defer { try? FileManager.default.removeItem(at: sound) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        silence.frameLength = 16_000
        try AVAudioFile(forWriting: sound, settings: format.settings).write(from: silence)
        let saved = try Data(contentsOf: sound)
        let chunk = MeetingAudioChunk(id: UUID(), sequence: 0, relativeFilePath: "tracks/synthetic.caf",
            presentationStart: .init(value: 0, timescale: 16_000), presentationEnd: .init(value: 16_000, timescale: 16_000),
            discontinuities: [], sha256: SHA256.hash(data: saved).map { String(format: "%02x", $0) }.joined(),
            byteCount: Int64(saved.count), finalizationState: .finalized)
        session.audioTracks = [MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic-input",
            sourceDisplayName: "Synthetic input", format: nil, timebase: session.timebase, health: .waiting, chunks: [chunk])]
        session.endedAt = session.startedAt.addingTimeInterval(1)
        session.state = .interrupted
        // The store makes the directory of a new recording itself and refuses one that is already there.
        try await store.create(session)
        let place = try await store.sessionDirectory(for: session.id).appendingPathComponent("tracks/synthetic.caf")
        try FileManager.default.copyItem(at: sound, to: place)
    }

    /// What a start no longer shares the store with: the time to read a long list of recordings,
    /// printed for the report. No limit is asserted, the number depends on the device.
    func testReadingAHundredRecordingsTakesMeasurableTime() async throws {
        #if targetEnvironment(simulator)
        try prepareWindowProfile()
        #endif
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MobileLinkScreen-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingSessionStore(rootDirectory: root)
        let configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic visit",
            microphone: .init(captureDeviceID: "synthetic-input", displayName: "Synthetic input"),
            audioStorageMode: .retainedFiles, speakerLabelsEnabled: false)
        for number in 0..<100 {
            var session = MeetingSession(configuration: configuration, timebase: .init(startedHostTime: 0,
                machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
            let track = UUID()
            var segments: [MeetingTranscriptSegment] = []
            for index in 0..<200 {
                let start = MeetingMediaTime(value: Int64(index) * 5_000, timescale: 1_000)
                let end = MeetingMediaTime(value: Int64(index) * 5_000 + 4_000, timescale: 1_000)
                let text: String = "Synthetic sentence \(number) \(index) about an invented visit."
                segments.append(MeetingTranscriptSegment(id: UUID(), start: start, end: end, sourceTrackID: track,
                    speakerID: nil, text: text, revision: 0, status: .final, overlap: .none, completeness: .complete,
                    attributionState: .unassigned, nativePrecision: .word, nativeUnitID: "synthetic-\(index)",
                    nativeSpeakerAssignment: .unassigned, nativeTiming: nil))
            }
            session.audioTracks = [MeetingAudioTrack(id: track, kind: .microphone, sourceIdentifier: "synthetic-input",
                sourceDisplayName: "Synthetic input", format: nil, timebase: session.timebase, health: .waiting, chunks: [])]
            session.transcriptSegments = segments
            session.state = .completed
            do { try await store.create(session) }
            catch { return XCTFail("record \(number) was not written: \(error)") }
        }
        // Independent caches read the same files. Measure both the cold list and its next two refreshes.
        func measure(_ reader: MeetingSessionStore, whole: Bool) async throws -> String {
            var milliseconds: [Int] = []
            for _ in 0..<3 {
                let began = ContinuousClock.now
                let listed = try await (whole ? reader.loadHistory() : reader.loadHistoryList())
                let elapsed = began.duration(to: .now).components
                milliseconds.append(Int(elapsed.seconds) * 1000 + Int(elapsed.attoseconds / 1_000_000_000_000_000))
                XCTAssertEqual(listed.count, 100)
                XCTAssertEqual(listed.reduce(0) { $0 + $1.segmentCount }, 20_000)
                XCTAssertEqual(listed.reduce(0) { $0 + $1.transcriptSegments.count }, whole ? 20_000 : 0)
                XCTAssertEqual(MeetingListSearch.transcriptMatches("sentence 77 123", in: listed).count, 1)
            }
            #if DEBUG
            let held = await reader.keptSegmentsForTesting
            XCTAssertEqual(held, whole ? 20_000 : 0)
            #endif
            return milliseconds.map(String.init).joined(separator: ",")
        }
        let full = try await measure(MeetingSessionStore(rootDirectory: root, keepsTranscripts: true), whole: true)
        let reader = MeetingSessionStore(rootDirectory: root)
        let times = try await measure(reader, whole: false)
        let fresh = MeetingSessionStore(rootDirectory: root)
        let before = ProcessInfo.processInfo.systemUptime
        _ = try await fresh.loadRecoverable()
        let screen = try await fresh.loadRecentHistory(limit: 16)
        let elapsed = (ProcessInfo.processInfo.systemUptime - before) * 1_000
        let fullList = try await fresh.loadHistoryList()
        XCTAssertEqual(screen, Array(fullList.prefix(16)))
        XCTAssertEqual(screen.count, 16)
        XCTAssertEqual(MeetingListSearch.transcriptMatches("sentence 77 123", in: fullList).count, 1)
        let history = MeetingHistorySnapshot(store: reader, keepsConcealed: true, firstPageSize: 16)
        await history.refresh()
        let first = try XCTUnwrap(history.sessions.first)
        history.open(first.id)
        try await until("The selected transcript opens") { history.sessions.first?.transcriptSegments.count == 200 }
        XCTAssertEqual(history.sessions.filter { !$0.transcriptSegments.isEmpty }.count, 1)
        history.open(nil)
        XCTAssertTrue(history.sessions.allSatisfy(\.needsTranscript))
        let line = "PICHI_MEASURE historyRead100ms=\(times) whole100ms=\(full) first16ms=\(Int(elapsed))"
        print(line)
        let attachment = XCTAttachment(string: line)
        attachment.name = "history-read-100"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor private final class LinkModel: ObservableObject {
        private(set) var microphoneReads = 0

        func readMicrophones() -> MeetingMicrophoneCatalogSnapshot {
            microphoneReads += 1
            return .init(identities: [], defaultCoreAudioUID: nil)
        }

        @Published var answersLink = true
        /// What the page was drawn with last.
        var shown = true
        var shownState: MeetingCoordinatorState?
    }

    private struct LinkedRoot: View {
        @ObservedObject var model: LinkModel
        @ObservedObject var coordinator: MeetingSessionCoordinator
        let store: any MeetingSessionStoring

        var body: some View {
            let services = AppServices.shared
            let _ = model.shown = model.answersLink
            MobileMeetingRoot(coordinator: coordinator, asr: services.asr, store: store,
                privacy: services.transcriptPrivacy, required: services.requiredResources,
                privacyActivation: services.privacyActivation,
                microphones: { [model] in model.readMicrophones() })
                .environment(\.mobileLinkAnswering, model.answersLink)
                .environment(\.scenePhase, .active)
                .onChange(of: coordinator.state) { _, state in model.shownState = state }
        }
    }

    private class Window {
        let window: UIWindow
        weak var previous: UIWindow?

        init<Content: View>(_ content: Content, style: UIUserInterfaceStyle = .unspecified) throws {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive })
            previous = scene.windows.first { $0.isKeyWindow }
            window = UIWindow(windowScene: scene)
            window.windowLevel = .init(rawValue: UIWindow.Level.normal.rawValue + 1)
            window.overrideUserInterfaceStyle = style
            window.rootViewController = UIHostingController(rootView: AdaptiveAppTheme(accent: SettingsStore.shared.accentColor) { content })
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
        }

        func image() -> UIImage {
            UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
        }

        func close() {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
    }

    private final class ScreenWindow: Window {
        init(phase: MobileLinkPhase, style: UIUserInterfaceStyle) throws {
            try super.init(MobileLinkScreen(phase: phase), style: style)
        }
    }

    private final class RootWindow: Window {
        init(coordinator: MeetingSessionCoordinator, store: any MeetingSessionStoring, model: LinkModel) throws {
            try super.init(LinkedRoot(model: model, coordinator: coordinator, store: store))
        }

        private var stacks: [UINavigationController] {
            func below(_ controller: UIViewController) -> [UINavigationController] {
                [controller as? UINavigationController].compactMap { $0 } + controller.children.flatMap(below)
            }
            return window.rootViewController.map(below) ?? []
        }

        /// Pages opened over the lists.
        var openPages: Int { stacks.reduce(0) { $0 + max(0, $1.viewControllers.count - 1) } }

        func goBack() {
            stacks.forEach { _ = $0.popToRootViewController(animated: false) }
            window.layoutIfNeeded()
        }
    }

    /// Forwards to a real store and counts how often the list of recordings is read.
    private actor CountingStore: MeetingSessionStoring {
        private let inner: MeetingSessionStore
        private let firstPage: AsyncStream<Void>?
        private let firstCatalog: AsyncStream<Void>?
        private(set) var pageLimits: [Int] = []
        private(set) var pageSize = 0
        private(set) var historyReads = 0
        private(set) var transcriptReads = 0
        private(set) var lastRead: MeetingSession?

        init(inner: MeetingSessionStore, firstPage: AsyncStream<Void>? = nil, firstCatalog: AsyncStream<Void>? = nil) {
            self.inner = inner
            self.firstPage = firstPage
            self.firstCatalog = firstCatalog
        }

        func loadRecentHistory(limit: Int) async throws -> [MeetingSession] {
            pageLimits.append(limit)
            let rows = try await inner.loadRecentHistory(limit: limit)
            pageSize = rows.count
            if let firstPage, pageLimits.count == 1 { for await _ in firstPage {} }
            return rows
        }

        func loadHistory() async throws -> [MeetingSession] {
            historyReads += 1
            let sessions = try await inner.loadHistory()
            lastRead = sessions.first
            if let firstCatalog, historyReads == 1 { for await _ in firstCatalog {} }
            return sessions
        }
        func create(_ session: MeetingSession) async throws { try await inner.create(session) }
        func save(_ session: MeetingSession) async throws { try await inner.save(session) }
        func load(id: MeetingSessionID) async throws -> MeetingSession? { try await inner.load(id: id) }
        func loadExistingSource(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws
            -> (session: MeetingSession, directory: URL)? {
            try await inner.loadExistingSource(id: id, expectedOwnership: expectedOwnership)
        }
        func loadTranscript(id: MeetingSessionID) async throws -> MeetingSession? {
            transcriptReads += 1
            return try await inner.loadTranscript(id: id)
        }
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
}
