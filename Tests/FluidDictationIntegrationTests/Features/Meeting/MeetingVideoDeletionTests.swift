import AppKit
import Combine
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class MeetingVideoDeletionTests: XCTestCase {
    private typealias Source = MeetingVideoPlaybackSource
    private static let callFiles: Set<String> = ["video.mp4", "video.json"], windowFiles: Set<String> = ["window.mov", "window.json"]

    private final class Shown: ObservableObject {
        @Published var meeting: MeetingSession
        init(_ meeting: MeetingSession) { self.meeting = meeting }
    }

    private struct Page: View {
        @ObservedObject var shown: Shown
        let notes = MeetingNotesModel { _, _ in throw CancellationError() }

        var body: some View {
            MeetingResultCanvas(
                session: self.shown.meeting,
                isQuiescent: true,
                canUndo: false,
                notes: self.notes,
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

        func names() throws -> Set<String> {
            let tracks = self.directory.appendingPathComponent("tracks")
            guard FileManager.default.fileExists(atPath: tracks.path) else { return [] }
            return Set(try FileManager.default.contentsOfDirectory(atPath: tracks.path))
        }
    }

    private var profile: PichiMeetingGuestProfile?
    private var folder: URL!
    private lazy var store = MeetingSessionStore(rootDirectory: self.folder)

    override func setUp() async throws {
        try await super.setUp()
        self.profile = try PichiMeetingGuestProfile(composingAccount: true)
        await FileLogger.shared.activateProfile(PrivateProfileStorage.current)
        self.folder = PichiMeetingUIFixtures.temporaryDirectory("MeetingVideoDeletionTests")
    }

    override func tearDown() async throws {
        await DebugLogger.shared.joinForProfileTransition()
        await FileLogger.shared.suspendForProfileTransition()
        self.profile?.restore()
        self.profile = nil
        await FileLogger.shared.activateProfile(PrivateProfileStorage.current)
        if let folder { try FileManager.default.removeItem(at: folder) }
        try await super.tearDown()
    }

    private func recording(in store: any MeetingSessionStoring, withWindow: Bool = false) async throws -> Recording {
        let session = try await MeetingWholeRecordingTests.recording(in: store)
        let recording = Recording(session: session, directory: try await store.sessionDirectory(for: session.id))
        for url in [Source.callVideo(in: recording.directory), Source.callTimeline(in: recording.directory)] {
            try Data("synthetic".utf8).write(to: url)
        }
        if withWindow {
            try MeetingWindowMovie(startSeconds: 0, endSeconds: 3, status: .completed).save(in: recording.directory)
            try Data("synthetic".utf8).write(to: MeetingWindowMovie.url(in: recording.directory))
        }
        return recording
    }

    private func open(withWindow: Bool) async throws -> (recording: Recording, shown: Shown, host: PichiMeetingUIHost) {
        PichiHostedAccessibility.turnOn(for: self)
        let recording = try await self.recording(in: MeetingSessionStore.shared, withWindow: withWindow)
        let id = recording.session.id
        addTeardownBlock { try? await MeetingSessionStore.shared.delete(id: id) }
        let shown = Shown(recording.session)
        let host = PichiMeetingUIHost(Page(shown: shown), size: NSSize(width: 1000, height: 900))
        await host.settle(timeout: 5) { self.has("delete", on: host) && self.has("play", on: host) }
        XCTAssertTrue(self.has("delete", on: host), host.dump())
        XCTAssertTrue(self.has("download", on: host), host.dump())
        return (recording, shown, host)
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
        let (recording, _, host) = try await self.open(withWindow: false)
        defer { host.close() }
        XCTAssertTrue(self.has("play", on: host), host.dump())
        let before = try recording.names()

        try await self.answer(false, on: host)
        XCTAssertEqual(try recording.names(), before)
        XCTAssertTrue(self.has("delete", on: host), "Cancel changes nothing")

        try await self.answer(true, on: host)
        await host.settle(timeout: 5) { !self.has("download", on: host) }
        for button in ["play", "download", "delete"] { XCTAssertFalse(self.has(button, on: host), button) }
        XCTAssertEqual(try recording.names(), before.subtracting(Self.callFiles))
        try await self.assertKept(recording, in: MeetingSessionStore.shared)
    }

    func testDeletingOnThePageKeepsTheWindowVideoAndItsButtons() async throws {
        let (recording, _, host) = try await self.open(withWindow: true)
        defer { host.close() }
        let before = try recording.names()
        try await self.answer(true, on: host)
        await host.settle(timeout: 5) { !self.has("delete", on: host) }
        XCTAssertFalse(self.has("delete", on: host))
        await host.settle(timeout: 0.5) { !self.has("download", on: host) }
        XCTAssertTrue(self.has("download", on: host))
        XCTAssertTrue(self.has("play", on: host))
        XCTAssertEqual(try recording.names(), before.subtracting(Self.callFiles))
        try await self.assertKept(recording, in: MeetingSessionStore.shared)
    }

    func testAnOpenPlayerOnThePageKeepsTheVideoUntilItIsClosed() async throws {
        let (recording, _, host) = try await self.open(withWindow: true)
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
        XCTAssertEqual(try recording.names(), before.subtracting(Self.callFiles))
    }

    func testDeletingTheAudioOfTheOpenMeetingLeavesOnlyButtonsOfTheWindowVideo() async throws {
        for withWindow in [true, false] {
            let (recording, shown, host) = try await self.open(withWindow: withWindow)
            defer { host.close() }
            var session = recording.session
            for index in session.audioTracks.indices { session.audioTracks[index].chunks = [] }
            session.retention.audioDeletedAt = Date()
            try await MeetingSessionStore.shared.save(session)
            try await MeetingSessionStore.shared.deleteAudioFiles(for: session.id, expectedOwnership: .guest)
            XCTAssertEqual(try recording.names(), withWindow ? Self.windowFiles : [])

            shown.meeting = session
            await host.settle(timeout: 5) { !self.has("delete", on: host) && self.has("download", on: host) == withWindow }
            XCTAssertFalse(self.has("delete", on: host), "window: \(withWindow)")
            XCTAssertEqual(self.has("download", on: host), withWindow)
        }
    }

    func testDeletingAudioFilesRemovesTheCallVideoAndKeepsTheTranscript() async throws {
        for withWindow in [true, false] {
            let recording = try await self.recording(in: self.store, withWindow: withWindow)
            XCTAssertTrue(try recording.names().isSuperset(of: Self.callFiles))
            try await self.store.deleteAudioFiles(for: recording.session.id, expectedOwnership: .guest)
            XCTAssertEqual(try recording.names(), withWindow ? Self.windowFiles : [])
            let saved = try await self.store.loadTranscript(id: recording.session.id)
            XCTAssertEqual(saved?.transcriptSegments.map(\.text), recording.session.transcriptSegments.map(\.text))
        }
    }

    func testVideoBeingWatchedIsRefusedAndStaysWhole() async throws {
        let recording = try await self.recording(in: self.store)
        try FileManager.default.removeItem(at: Source.callVideo(in: recording.directory))
        try await MeetingVideoFixture.write(in: recording.directory, hostSeconds: 1)
        let files = [Source.callVideo(in: recording.directory), Source.callTimeline(in: recording.directory)]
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

        let model = MeetingVideoDeletionModel(store: self.store)
        await model.check(recording.session)
        model.ask(about: recording.session)
        let request = try XCTUnwrap(model.request)
        let refused = await model.delete(request)
        XCTAssertFalse(refused)
        XCTAssertEqual(model.failure, .inUse)
        XCTAssertFalse(model.isDeleting)
        XCTAssertEqual(model.videoSessionID, recording.session.id)
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)

        try await playback.prepareForPrivateProfileTransition()
        let deleted = await model.delete(request)
        XCTAssertTrue(deleted)
        XCTAssertNil(model.videoSessionID)
        XCTAssertTrue(try recording.names().isDisjoint(with: Self.callFiles))
    }

    func testOnlyACallVideoCanBeDeletedEvenADamagedOne() async throws {
        let recording = try await self.recording(in: self.store, withWindow: true), id = recording.session.id
        let model = MeetingVideoDeletionModel(store: self.store)
        await model.check(recording.session)
        XCTAssertEqual(model.videoSessionID, id)
        try FileManager.default.removeItem(at: Source.callTimeline(in: recording.directory))
        try Data().write(to: Source.callVideo(in: recording.directory))
        await model.check(recording.session)
        XCTAssertEqual(model.videoSessionID, id, "An empty video without its times can still be deleted")
        try FileManager.default.removeItem(at: Source.callVideo(in: recording.directory))
        await model.check(recording.session)
        XCTAssertNil(model.videoSessionID, "The window video has no Delete button")
    }

    func testDeletingAfterTheNextMeetingWasCheckedKeepsTheNextMeetingsVideo() async throws {
        let first = try await self.recording(in: self.store), second = try await self.recording(in: self.store)
        let firstNames = try first.names(), secondNames = try second.names()
        let model = MeetingVideoDeletionModel(store: self.store)
        await model.check(first.session)
        model.ask(about: first.session)
        let request = try XCTUnwrap(model.request)
        await model.check(second.session)

        let deleted = await model.delete(request)
        XCTAssertTrue(deleted)
        XCTAssertEqual(try first.names(), firstNames.subtracting(Self.callFiles))
        XCTAssertEqual(try second.names(), secondNames)
        XCTAssertEqual(model.videoSessionID, second.session.id)
    }

    func testTheConfirmedMeetingLosesItsVideoAndTheNextOneKeepsItsFilesAndButtons() async throws {
        let (first, shown, host) = try await self.open(withWindow: false)
        defer { host.close() }
        let second = try await self.recording(in: MeetingSessionStore.shared), id = second.session.id
        addTeardownBlock { try? await MeetingSessionStore.shared.delete(id: id) }
        let firstNames = try first.names(), secondNames = try second.names()
        var next = second.session
        next.title = "Synthetic next call"

        try await self.answer(true, on: host)
        shown.meeting = next
        await host.settle(timeout: 5) {
            (try? first.names().isDisjoint(with: Self.callFiles)) == true
                && AccessibilityTree.texts(under: host.view).contains(next.title)
                && self.has("play", on: host) && self.has("delete", on: host)
        }
        XCTAssertEqual(try first.names(), firstNames.subtracting(Self.callFiles))
        XCTAssertEqual(try second.names(), secondNames)
        XCTAssertTrue(AccessibilityTree.texts(under: host.view).contains(next.title), host.dump())
        for button in ["play", "download", "delete"] { XCTAssertTrue(self.has(button, on: host), button) }
        XCTAssertNil(host.window.attachedSheet)
    }

    func testAnotherRequestWaitsForTheFirst() async throws {
        let recording = try await self.recording(in: self.store)
        let store = HeldStore(directory: recording.directory, entered: expectation(description: "The folder is looked up"))
        let model = MeetingVideoDeletionModel(store: store)
        model.ask(about: recording.session)
        let request = try XCTUnwrap(model.request)
        model.request = nil
        let first = Task { await model.delete(request) }
        await fulfillment(of: [store.entered], timeout: 10)
        XCTAssertTrue(model.isDeleting)
        model.ask(about: recording.session)
        XCTAssertNil(model.request)
        let second = await model.delete(request)
        XCTAssertFalse(second)
        XCTAssertTrue(model.isDeleting)

        await store.release()
        let deleted = await first.value
        XCTAssertTrue(deleted)
        XCTAssertFalse(model.isDeleting)
        XCTAssertTrue(try recording.names().isDisjoint(with: Self.callFiles))
        let lookups = await store.lookups
        XCTAssertEqual(lookups, 1)
    }

    func testAProfileChangeKeepsTheVideoWithoutAnError() async throws {
        let recording = try await self.recording(in: self.store), before = try recording.names()
        let model = MeetingVideoDeletionModel(store: self.store)
        await model.check(recording.session)
        model.ask(about: recording.session)
        let earlier = try XCTUnwrap(model.request)
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID()))
        let late = await model.delete(earlier)
        XCTAssertFalse(late)
        XCTAssertNil(model.failure)

        let store = HeldStore(directory: recording.directory, entered: expectation(description: "The folder is looked up"))
        let held = MeetingVideoDeletionModel(store: store)
        held.ask(about: recording.session)
        let request = try XCTUnwrap(held.request)
        let deletion = Task { await held.delete(request) }
        await fulfillment(of: [store.entered], timeout: 10)
        PrivateProfileStorage.closeAdmission()
        await store.release()
        let deleted = await deletion.value
        XCTAssertFalse(deleted)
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
        let model = MeetingVideoDeletionModel(store: self.store)
        await model.check(session)
        model.ask(about: session)
        let request = try XCTUnwrap(model.request)

        let reading = MeetingAudioReading(session.id)
        let refused = await model.delete(request)
        XCTAssertFalse(refused)
        XCTAssertEqual(model.failure, .inUse)
        withExtendedLifetime(reading) {}

        try await self.store.delete(id: session.id)
        let deleted = await model.delete(request)
        XCTAssertFalse(deleted)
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
