import AppKit
@preconcurrency import AVFoundation
import Combine
import Darwin
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class MeetingVideoDeletionTests: XCTestCase {
    private static let videoFiles: Set<String> = ["window.mov", "window.json"]

    private final class Shown: ObservableObject {
        @Published var meeting: MeetingSession
        @Published var isWaiting = false
        @Published var isQuiescent = true
        init(_ meeting: MeetingSession) { self.meeting = meeting }
    }

    private struct Page: View {
        @ObservedObject var shown: Shown
        let notes = MeetingNotesModel { _, _ in throw CancellationError() }

        var body: some View {
            MeetingResultCanvas(
                session: self.shown.meeting,
                isQuiescent: self.shown.isQuiescent,
                canUndo: false,
                notes: self.notes,
                isWaiting: self.shown.isWaiting,
                onCopyTranscript: { _, _ in true },
                onExportTranscript: { _, _, _ in },
                onReassignSegments: { _, _ in },
                onEditTranscriptSegments: { _, _ in nil },
                onNameUnknownSegment: { _, _ in },
                onUndo: { false },
                onRenameSession: { _ in },
                onAssignSpeakers: { _ in nil },
                onClose: nil
            )
        }
    }

    private struct Recording {
        let session: MeetingSession
        let directory: URL
        var movie: URL { MeetingWindowMovie.url(in: self.directory) }
        var index: URL { MeetingWindowMovie.index(in: self.directory) }

        func names() throws -> Set<String> {
            let tracks = self.directory.appendingPathComponent("tracks")
            guard FileManager.default.fileExists(atPath: tracks.path) else { return [] }
            return Set(try FileManager.default.contentsOfDirectory(atPath: tracks.path))
        }
    }

    private var profile: PichiMeetingGuestProfile?
    private var folder: URL!
    private var isFree = true
    private let suite = "MeetingVideoDeletionTests.\(UUID().uuidString)"
    private lazy var store = MeetingSessionStore(rootDirectory: self.folder)

    override func setUp() async throws {
        try await super.setUp()
        self.profile = try PichiMeetingGuestProfile(composingAccount: true)
        await FileLogger.shared.activateProfile(PrivateProfileStorage.current)
        // /var is a link on macOS, and a path through a link is refused.
        let physical = try XCTUnwrap(realpath(PichiMeetingUIFixtures.temporaryDirectory("MeetingVideoDeletionTests").path, nil))
        defer { free(physical) }
        self.folder = URL(fileURLWithPath: String(cString: physical), isDirectory: true)
    }

    override func tearDown() async throws {
        await DebugLogger.shared.joinForProfileTransition()
        await FileLogger.shared.suspendForProfileTransition()
        self.profile?.restore()
        self.profile = nil
        await FileLogger.shared.activateProfile(PrivateProfileStorage.current)
        UserDefaults.standard.removePersistentDomain(forName: self.suite)
        if let folder { try FileManager.default.removeItem(at: folder) }
        try await super.tearDown()
    }

    private func storage(
        _ store: (any MeetingSessionStoring)? = nil,
        canRemove: @escaping @MainActor @Sendable (UUID) -> Bool = { _ in true }
    ) -> MeetingVideoStorage {
        MeetingVideoStorage(
            store: store ?? self.store,
            settings: SettingsStore(defaults: UserDefaults(suiteName: self.suite) ?? UserDefaults(), initializeDesktop: false),
            isCurrent: { PrivateProfileStorage.isReadable($0) && PrivateProfileStorage.acceptsNewWork },
            canRemove: canRemove
        )
    }

    private func recording(in store: any MeetingSessionStoring) async throws -> Recording {
        let session = try await MeetingWholeRecordingTests.recording(in: store)
        let recording = Recording(session: session, directory: try await store.sessionDirectory(for: session.id))
        try self.addVideo(to: recording)
        return recording
    }

    private func addVideo(to recording: Recording) throws {
        try FileManager.default.createDirectory(at: recording.movie.deletingLastPathComponent(), withIntermediateDirectories: true)
        try MeetingWindowMovie(startSeconds: 0, endSeconds: 3, status: .completed).save(in: recording.directory)
        try Data("synthetic".utf8).write(to: recording.movie)
    }

    private func open() async throws -> (recording: Recording, shown: Shown, host: PichiMeetingUIHost) {
        PichiHostedAccessibility.turnOn(for: self)
        let recording = try await self.recording(in: MeetingSessionStore.shared)
        let id = recording.session.id
        addTeardownBlock { try? await MeetingSessionStore.shared.delete(id: id) }
        let shown = Shown(recording.session)
        let host = PichiMeetingUIHost(Page(shown: shown), size: NSSize(width: 1000, height: 900))
        await host.settle(timeout: 5) { self.has("delete", on: host) && self.has("play", on: host) }
        for button in ["play", "download", "delete"] { XCTAssertTrue(self.has(button, on: host), host.dump()) }
        return (recording, shown, host)
    }

    private func assertRefused(
        _ recording: Recording,
        session: MeetingSession? = nil,
        profile: PrivateProfileSnapshot = PrivateProfileStorage.current,
        by storage: MeetingVideoStorage,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ check: (any Error) -> Void
    ) async throws {
        let before = try recording.names()
        XCTAssertTrue(before.isSuperset(of: Self.videoFiles), file: file, line: line)
        do {
            try await storage.deleteVideo(of: session ?? recording.session, profile: profile)
            XCTFail("The video was deleted", file: file, line: line)
        } catch { check(error) }
        XCTAssertEqual(try recording.names(), before, file: file, line: line)
    }

    private func isBusy(_ error: any Error) -> Bool {
        if case MeetingCoordinatorError.activityInProgress = error { return true }
        return false
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<1000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), what)
    }

    private func has(_ button: String, on host: PichiMeetingUIHost) -> Bool {
        AccessibilityTree.element("meeting.video.\(button)", under: host.view) != nil
    }

    private func press(_ button: String, on host: PichiMeetingUIHost) throws {
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element("meeting.video.\(button)", under: host.view), host.dump()))
    }

    private func answer(_ isConfirmed: Bool, on host: PichiMeetingUIHost) async throws {
        try self.press("delete", on: host)
        let sheet = await host.presentedSheet()
        let alert = try XCTUnwrap(sheet, "Deleting asks for confirmation")
        let button = isConfirmed
            ? PichiMeetingUIHost.actionButton(in: alert)
            : PichiMeetingUIHost.alertButtons(in: alert).first { $0.keyEquivalent == "\u{1b}" }
        try XCTUnwrap(button, PichiMeetingUIHost.describeButtons(in: alert)).performClick(nil)
        await host.settle(timeout: 3) { host.window.attachedSheet !== alert }
    }

    private func assertKept(_ recording: Recording, in store: any MeetingSessionStoring, file: StaticString = #filePath, line: UInt = #line) async throws {
        let saved = try await store.load(id: recording.session.id)
        XCTAssertEqual(saved?.hasFinalizedAudio, true, file: file, line: line)
        XCTAssertEqual(saved?.transcriptSegments.map(\.text), recording.session.transcriptSegments.map(\.text), file: file, line: line)
    }

    func testDeletingOnThePageRemovesTheVideoWithItsButtonsAndKeepsSoundAndText() async throws {
        let (recording, _, host) = try await self.open()
        defer { host.close() }
        let before = try recording.names()

        try await self.answer(false, on: host)
        XCTAssertEqual(try recording.names(), before)
        for button in ["play", "download", "delete"] { XCTAssertTrue(self.has(button, on: host), "Cancel changes nothing: \(button)") }

        try await self.answer(true, on: host)
        await host.settle(timeout: 5) { !self.has("download", on: host) }
        for button in ["play", "download", "delete"] { XCTAssertFalse(self.has(button, on: host), button) }
        XCTAssertEqual(try recording.names(), before.subtracting(Self.videoFiles))
        try await self.assertKept(recording, in: MeetingSessionStore.shared)
    }

    func testAnOpenPlayerOnThePageKeepsTheVideoUntilItIsClosed() async throws {
        let (recording, _, host) = try await self.open()
        defer { host.close() }
        let before = try recording.names()
        try self.press("play", on: host)
        await host.settle(timeout: 10) { host.playerSays("Pause playback") }
        XCTAssertTrue(host.playerSays("Pause playback"), host.dump())

        try await self.answer(true, on: host)
        func refusal() -> NSButton? {
            let buttons = host.window.attachedSheet.map { PichiMeetingUIHost.alertButtons(in: $0) } ?? []
            return buttons.count == 1 ? buttons[0] : nil
        }
        await host.settle(timeout: 5) { refusal() != nil }
        let confirm = try XCTUnwrap(refusal(), "The page says why the video stays")
        let texts = AccessibilityTree.texts(under: try XCTUnwrap(host.window.attachedSheet?.contentView))
        let reason = AppLocalization.text("The meeting is being played, downloaded or shared. Close the player or wait, then try again.")
        XCTAssertTrue(texts.contains(reason), "\(texts.sorted())")
        confirm.performClick(nil)
        await host.settle(timeout: 3) { host.window.attachedSheet == nil }
        XCTAssertEqual(try recording.names(), before)
        XCTAssertTrue(self.has("delete", on: host))

        try await host.closePlayer()
        await host.settle(timeout: 5) { !MeetingAudioReading.isActive(recording.session.id) }
        try await self.answer(true, on: host)
        await host.settle(timeout: 5) { !self.has("delete", on: host) }
        XCTAssertEqual(try recording.names(), before.subtracting(Self.videoFiles))
    }

    func testTheVideoOutlivesDeletedAudioOnThePageAndCanStillBeDeleted() async throws {
        let (recording, shown, host) = try await self.open()
        defer { host.close() }
        var session = recording.session
        for index in session.audioTracks.indices { session.audioTracks[index].chunks = [] }
        session.retention.audioDeletedAt = Date()
        try await MeetingSessionStore.shared.save(session)
        try await MeetingSessionStore.shared.deleteAudioFiles(for: session.id, expectedOwnership: .guest)
        shown.meeting = session
        await host.settle(timeout: 5) { !self.has("play", on: host) }
        XCTAssertFalse(self.has("play", on: host))
        XCTAssertTrue(self.has("download", on: host))
        XCTAssertTrue(self.has("delete", on: host))
        XCTAssertEqual(try recording.names(), Self.videoFiles)

        try await self.answer(true, on: host)
        await host.settle(timeout: 5) { !self.has("delete", on: host) && !self.has("download", on: host) }
        for button in ["download", "delete"] { XCTAssertFalse(self.has(button, on: host), button) }
        XCTAssertEqual(try recording.names(), [])
        let saved = try await MeetingSessionStore.shared.loadTranscript(id: session.id)
        XCTAssertEqual(saved?.transcriptSegments.map(\.text), recording.session.transcriptSegments.map(\.text))
    }

    func testTheButtonOfAMeetingThatIsBusyOrWaitsForItsTranscriptIsOff() async throws {
        let (_, shown, host) = try await self.open()
        defer { host.close() }
        func isEnabled() -> Bool? { AccessibilityTree.element("meeting.video.delete", under: host.view).flatMap(AccessibilityTree.isEnabled) }
        XCTAssertEqual(isEnabled(), true)
        for flag in [(\Shown.isWaiting, true), (\Shown.isQuiescent, false)] {
            shown[keyPath: flag.0] = flag.1
            await host.settle(timeout: 3) { isEnabled() == false }
            XCTAssertEqual(isEnabled(), false)
            shown[keyPath: flag.0] = !flag.1
            await host.settle(timeout: 3) { isEnabled() == true }
            XCTAssertEqual(isEnabled(), true)
        }
    }

    func testAnIndexLeftWithoutItsMovieCanBeDeletedOnThePage() async throws {
        let (recording, _, host) = try await self.open()
        defer { host.close() }
        let before = try recording.names()
        XCTAssertEqual(chflags(recording.index.path, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(recording.index.path, 0) }
        try await self.answer(true, on: host)
        await host.settle(timeout: 5) { host.window.attachedSheet != nil && !self.has("download", on: host) }
        let alert = try XCTUnwrap(host.window.attachedSheet, "The failure is shown")
        try XCTUnwrap(PichiMeetingUIHost.alertButtons(in: alert).first).performClick(nil)
        await host.settle(timeout: 3) { host.window.attachedSheet == nil }
        XCTAssertEqual(try recording.names(), before.subtracting(["window.mov"]))
        for button in ["play", "download"] { XCTAssertFalse(self.has(button, on: host), button) }
        XCTAssertTrue(self.has("delete", on: host), host.dump())

        XCTAssertEqual(chflags(recording.index.path, 0), 0)
        try await self.answer(true, on: host)
        await host.settle(timeout: 5) { !self.has("delete", on: host) }
        XCTAssertFalse(self.has("delete", on: host))
        XCTAssertEqual(try recording.names(), before.subtracting(Self.videoFiles))
    }

    func testAScreenRecordingHasNoButtonAndIsRefused() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let recording = try await self.recording(in: self.store)
        var screen = recording.session
        screen.isScreenRecording = true
        let model = MeetingVideoDeletionModel(storage: self.storage())
        await model.check(screen)
        XCTAssertNil(model.videoSessionID)
        try await self.assertRefused(recording, session: screen, by: self.storage()) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .featureUnsupported)
        }

        let notes = MeetingNotesModel { _, _ in throw CancellationError() }
        let page = MeetingScreenDetail(session: screen, notes: notes, onRename: nil, store: self.store)
        let host = PichiMeetingUIHost(page, size: NSSize(width: 1000, height: 900))
        defer { host.close() }
        await host.settle(timeout: 5) { self.has("download", on: host) }
        XCTAssertTrue(self.has("download", on: host), host.dump())
        XCTAssertFalse(self.has("delete", on: host))
    }

    private func coordinator(processing: PichiMeetingUIStubProcessing) throws -> MeetingSessionCoordinator {
        let capture = PichiMeetingUIStubCapture(), track = PichiMeetingUICoordinators.microphoneTrack()
        capture.startResult = MeetingCaptureStartResult(tracks: [track], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [track], stoppedAt: Date())
        processing.isHeld = true
        return try PichiMeetingUICoordinators.make(store: self.store, capture: capture, processing: processing)
    }

    private func start(_ coordinator: MeetingSessionCoordinator) async throws -> MeetingSession {
        try await coordinator.startRecording(configuration: MeetingCaptureConfiguration(
            mode: .inRoom,
            title: "Synthetic",
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
        ))
    }

    func testAMeetingBeingRecordedOrTranscribedKeepsItsVideoUntilItIsFree() async throws {
        let processing = PichiMeetingUIStubProcessing()
        let coordinator = try self.coordinator(processing: processing)
        let storage = self.storage(canRemove: { coordinator.canCorrectTranscript($0) })
        let session = try await self.start(coordinator)
        let recording = Recording(session: session, directory: try await self.store.sessionDirectory(for: session.id))
        try self.addVideo(to: recording)
        try await self.assertRefused(recording, by: storage) { XCTAssertTrue(self.isBusy($0), "Recording: \($0)") }

        let result = Task { try await coordinator.stopAndTranscribe() }
        try await self.waitUntil("The transcription starts") { coordinator.isProcessing }
        try await self.assertRefused(recording, by: storage) { XCTAssertTrue(self.isBusy($0), "Transcribing: \($0)") }

        processing.finish()
        _ = try await result.value
        try await self.waitUntil("The meeting is free") { coordinator.isQuiescent && coordinator.canCorrectTranscript(session.id) }
        try await storage.deleteVideo(of: session, profile: PrivateProfileStorage.current)
        XCTAssertTrue(try recording.names().isDisjoint(with: Self.videoFiles))
        await coordinator.shutdownForTermination()
    }

    func testAMeetingWaitingForItsTranscriptKeepsItsVideo() async throws {
        let recording = try await self.recording(in: self.store)
        let processing = PichiMeetingUIStubProcessing()
        let coordinator = try self.coordinator(processing: processing)
        let storage = self.storage(canRemove: { coordinator.canCorrectTranscript($0) })
        _ = try await self.start(coordinator)
        let result = Task { try await coordinator.stopAndTranscribe() }
        try await self.waitUntil("Another meeting is transcribed") {
            coordinator.isProcessing && coordinator.canCorrectTranscript(recording.session.id)
        }
        XCTAssertTrue(coordinator.queueProcessing(sessionID: recording.session.id))
        try await self.assertRefused(recording, by: storage) { XCTAssertTrue(self.isBusy($0), "\($0)") }
        processing.finish()
        _ = try await result.value
        await coordinator.shutdownForTermination()
    }

    func testWorkThatBeginsWhileTheFolderIsFoundKeepsTheVideoAndIsExplained() async throws {
        let recording = try await self.recording(in: self.store), before = try recording.names()
        let store = HeldStore(directory: recording.directory, entered: expectation(description: "The folder is looked up"))
        let model = MeetingVideoDeletionModel(storage: self.storage(store, canRemove: { _ in self.isFree }))
        model.ask(about: recording.session)
        let request = try XCTUnwrap(model.request)
        let deletion = Task { await model.delete(request) }
        await fulfillment(of: [store.entered], timeout: 10)
        self.isFree = false
        await store.release()
        await deletion.value
        XCTAssertEqual(model.failure, .busy)
        XCTAssertEqual(try recording.names(), before)
    }

    private func writeMovie(in directory: URL) async throws {
        let encoding = MeetingVideoEncoding(size: CGSize(width: 320, height: 192), quality: .p720)
        let writer = try MeetingWindowMovieWriter(directory: directory, origin: .zero, encoding: encoding)
        var frame: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        let created = CVPixelBufferCreate(nil, encoding.width, encoding.height, kCVPixelFormatType_32BGRA, attributes, &frame)
        XCTAssertEqual(created, kCVReturnSuccess)
        let pixels = try XCTUnwrap(frame)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)), 80, CVPixelBufferGetDataSize(pixels))
        CVPixelBufferUnlockBaseAddress(pixels, [])
        try writer.append(pixels, at: CMTime(value: 1, timescale: 4))
        try writer.append(pixels, at: CMTime(value: 3, timescale: 4))
        let status = await writer.finish(at: CMTime(value: 1, timescale: 1), reason: .completed)
        XCTAssertEqual(status, .completed)
    }

    func testVideoBeingWatchedIsRefusedAndStaysWhole() async throws {
        let recording = try await self.recording(in: self.store)
        let files = [recording.movie, recording.index]
        for file in files { try FileManager.default.removeItem(at: file) }
        try await self.writeMovie(in: recording.directory)
        let before = try files.map { try Data(contentsOf: $0) }
        let playback = MeetingSegmentPlayback(store: self.store)
        defer { playback.stop() }
        let started = expectation(description: "The meeting plays")
        started.assertForOverFulfill = false
        let observation = playback.progress.$isPlaying.sink { if $0 { started.fulfill() } }
        defer { observation.cancel() }
        playback.playWindowVideo(in: recording.session, places: [])
        await fulfillment(of: [started], timeout: 30)
        XCTAssertEqual(playback.windowVideo, .completed)

        let model = MeetingVideoDeletionModel(storage: self.storage())
        await model.check(recording.session)
        model.ask(about: recording.session)
        let request = try XCTUnwrap(model.request)
        await model.delete(request)
        XCTAssertEqual(model.failure, .inUse)
        XCTAssertFalse(model.isDeleting)
        XCTAssertEqual(model.videoSessionID, recording.session.id)
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)

        try await playback.prepareForPrivateProfileTransition()
        await model.delete(request)
        XCTAssertNil(model.videoSessionID)
        XCTAssertTrue(try recording.names().isDisjoint(with: Self.videoFiles))
    }

    func testAVideoInAnyStateCanBeDeleted() async throws {
        let storage = self.storage()
        let states: [(String, (Recording) throws -> Void)] = [
            ("interrupted", { try MeetingWindowMovie(startSeconds: 0, endSeconds: nil, status: .recording).save(in: $0.directory) }),
            ("empty", { try Data().write(to: $0.movie) }),
            ("damaged index", { try Data("{".utf8).write(to: $0.index) }),
            ("no index", { try FileManager.default.removeItem(at: $0.index) }),
            ("no movie", { try FileManager.default.removeItem(at: $0.movie) })
        ]
        for (name, change) in states {
            let recording = try await self.recording(in: self.store), before = try recording.names()
            try change(recording)
            let found = await storage.hasVideo(of: recording.session)
            XCTAssertTrue(found, name)
            for _ in 0..<2 {
                try await storage.deleteVideo(of: recording.session, profile: PrivateProfileStorage.current)
                XCTAssertEqual(try recording.names(), before.subtracting(Self.videoFiles), name)
            }
            let left = await storage.hasVideo(of: recording.session)
            XCTAssertFalse(left, name)
            try await self.assertKept(recording, in: self.store)
        }
    }

    func testAnotherOwnerOrProfileOrACancelledRequestDeletesNothing() async throws {
        let recording = try await self.recording(in: self.store), storage = self.storage()
        var foreign = recording.session
        foreign.profileOwnership = MeetingProfileOwnership(
            profileID: "other",
            issuer: nil,
            subject: nil,
            internalUserID: nil,
            organizationID: nil,
            workspaceID: nil
        )
        try await self.assertRefused(recording, session: foreign, by: storage) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadNoPermission)
        }
        let current = PrivateProfileStorage.current
        let previous = PrivateProfileSnapshot(
            id: current.id,
            context: nil,
            generation: UUID(),
            rootDirectory: current.rootDirectory,
            legacyRootDirectory: current.legacyRootDirectory,
            isReadable: true
        )
        try await self.assertRefused(recording, profile: previous, by: storage) { XCTAssertTrue($0 is CancellationError) }

        let before = try recording.names()
        let store = HeldStore(directory: recording.directory, entered: expectation(description: "The folder is looked up"))
        let model = MeetingVideoDeletionModel(storage: self.storage(store))
        model.ask(about: recording.session)
        let request = try XCTUnwrap(model.request)
        let deletion = Task { await model.delete(request) }
        await fulfillment(of: [store.entered], timeout: 10)
        deletion.cancel()
        await store.release()
        await deletion.value
        XCTAssertNil(model.failure)
        XCTAssertEqual(try recording.names(), before)
    }

    func testDeletingThroughALinkLeavesForeignFiles() async throws {
        let recording = try await self.recording(in: self.store), manager = FileManager.default, storage = self.storage()
        let foreign = self.folder.appendingPathComponent("foreign.mov")
        try manager.moveItem(at: recording.movie, to: foreign)
        try manager.createSymbolicLink(at: recording.movie, withDestinationURL: foreign)
        try await storage.deleteVideo(of: recording.session, profile: PrivateProfileStorage.current)
        XCTAssertEqual(try Data(contentsOf: foreign), Data("synthetic".utf8), "Only the link is removed")
        XCTAssertTrue(try recording.names().isDisjoint(with: Self.videoFiles))

        try self.addVideo(to: recording)
        let outside = self.folder.appendingPathComponent("outside"), tracks = recording.directory.appendingPathComponent("tracks")
        try manager.moveItem(at: tracks, to: outside)
        try manager.createSymbolicLink(at: tracks, withDestinationURL: outside)
        let found = await storage.hasVideo(of: recording.session)
        XCTAssertFalse(found)
        try await self.assertRefused(recording, by: storage) { XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteUnknown) }
        for name in Self.videoFiles { XCTAssertTrue(manager.fileExists(atPath: outside.appendingPathComponent(name).path), name) }
    }

    func testDeletingAfterTheNextMeetingWasCheckedKeepsTheNextMeetingsVideo() async throws {
        let first = try await self.recording(in: self.store), second = try await self.recording(in: self.store)
        let firstNames = try first.names(), secondNames = try second.names()
        let model = MeetingVideoDeletionModel(storage: self.storage())
        await model.check(first.session)
        model.ask(about: first.session)
        let request = try XCTUnwrap(model.request)
        await model.check(second.session)

        await model.delete(request)
        XCTAssertEqual(try first.names(), firstNames.subtracting(Self.videoFiles))
        XCTAssertEqual(try second.names(), secondNames)
        XCTAssertEqual(model.videoSessionID, second.session.id)
    }

    func testTheConfirmedMeetingLosesItsVideoAndTheNextOneKeepsItsFilesAndButtons() async throws {
        let (first, shown, host) = try await self.open()
        defer { host.close() }
        let second = try await self.recording(in: MeetingSessionStore.shared), id = second.session.id
        addTeardownBlock { try? await MeetingSessionStore.shared.delete(id: id) }
        let firstNames = try first.names(), secondNames = try second.names()
        var next = second.session
        next.title = "Synthetic next call"

        try await self.answer(true, on: host)
        shown.meeting = next
        await host.settle(timeout: 5) {
            (try? first.names().isDisjoint(with: Self.videoFiles)) == true
                && AccessibilityTree.texts(under: host.view).contains(next.title)
                && self.has("play", on: host) && self.has("delete", on: host)
        }
        XCTAssertEqual(try first.names(), firstNames.subtracting(Self.videoFiles))
        XCTAssertEqual(try second.names(), secondNames)
        XCTAssertTrue(AccessibilityTree.texts(under: host.view).contains(next.title), host.dump())
        for button in ["play", "download", "delete"] { XCTAssertTrue(self.has(button, on: host), button) }
        XCTAssertNil(host.window.attachedSheet)
    }

    func testAnotherRequestWaitsForTheFirst() async throws {
        let recording = try await self.recording(in: self.store)
        let store = HeldStore(directory: recording.directory, entered: expectation(description: "The folder is looked up"))
        let model = MeetingVideoDeletionModel(storage: self.storage(store))
        model.ask(about: recording.session)
        let request = try XCTUnwrap(model.request)
        model.request = nil
        let first = Task { await model.delete(request) }
        await fulfillment(of: [store.entered], timeout: 10)
        XCTAssertTrue(model.isDeleting)
        model.ask(about: recording.session)
        XCTAssertNil(model.request)
        await model.delete(request)
        XCTAssertTrue(model.isDeleting)

        await store.release()
        await first.value
        XCTAssertFalse(model.isDeleting)
        XCTAssertTrue(try recording.names().isDisjoint(with: Self.videoFiles))
        let lookups = await store.lookups
        XCTAssertEqual(lookups, 1)
    }

    func testAProfileChangeKeepsTheVideoWithoutAnError() async throws {
        let recording = try await self.recording(in: self.store), before = try recording.names()
        let model = MeetingVideoDeletionModel(storage: self.storage())
        await model.check(recording.session)
        model.ask(about: recording.session)
        let earlier = try XCTUnwrap(model.request)
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID()))
        await model.delete(earlier)
        XCTAssertNil(model.failure)

        let store = HeldStore(directory: recording.directory, entered: expectation(description: "The folder is looked up"))
        let held = MeetingVideoDeletionModel(storage: self.storage(store))
        held.ask(about: recording.session)
        let request = try XCTUnwrap(held.request)
        let deletion = Task { await held.delete(request) }
        await fulfillment(of: [store.entered], timeout: 10)
        PrivateProfileStorage.closeAdmission()
        await store.release()
        await deletion.value
        XCTAssertNil(held.failure)
        XCTAssertFalse(held.isDeleting)
        XCTAssertEqual(try recording.names(), before)
    }

    func testFailuresAreShownAndTheLogTellsNothingOfTheMeeting() async throws {
        let recording = try await self.recording(in: self.store)
        var session = recording.session
        let title = "Synthetic title \(UUID().uuidString)"
        session.title = title
        try await self.store.save(session)
        let model = MeetingVideoDeletionModel(storage: self.storage())
        await model.check(session)
        model.ask(about: session)
        let request = try XCTUnwrap(model.request)

        let reading = MeetingAudioReading(session.id)
        await model.delete(request)
        XCTAssertEqual(model.failure, .inUse)
        withExtendedLifetime(reading) {}

        try await self.store.delete(id: session.id)
        await model.delete(request)
        XCTAssertEqual(model.failure, .other)

        let marker = "Synthetic line \(UUID().uuidString)"
        DebugLogger.shared.info(marker, source: "MeetingVideoDeletionTests")
        let control = await MeetingDiagnosticsLog.lines(containing: marker)
        XCTAssertEqual(control.count, 1, "The log is written")
        for secret in [title, self.folder.lastPathComponent] {
            let lines = await MeetingDiagnosticsLog.lines(containing: secret)
            XCTAssertEqual(lines, [])
        }
    }
}

private actor HeldStore: MeetingSessionStoring {
    nonisolated let entered: XCTestExpectation
    private let directory: URL
    private var held: CheckedContinuation<Void, Never>?
    private(set) var lookups = 0

    init(directory: URL, entered: XCTestExpectation) {
        self.directory = directory
        self.entered = entered
    }

    func release() {
        self.held?.resume()
        self.held = nil
    }

    func existingSessionDirectory(for id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws -> URL? {
        self.lookups += 1
        await withCheckedContinuation {
            self.held = $0
            self.entered.fulfill()
        }
        return self.directory
    }

    func create(_ session: MeetingSession) async throws {}
    func save(_ session: MeetingSession) async throws {}
    func load(id: MeetingSessionID) async throws -> MeetingSession? { nil }
    func loadAll() async throws -> [MeetingSession] { [] }
    func loadRecoverable() async throws -> [MeetingSession] { [] }
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL { throw CocoaError(.featureUnsupported) }
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? { nil }
    func delete(id: MeetingSessionID) async throws {}
    func deleteAudioFiles(for id: MeetingSessionID) async throws {}
}
