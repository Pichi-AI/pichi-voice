@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// A meeting that was saved without speakers gets them from its saved audio.
@MainActor
final class MeetingMissingSpeakersTests: XCTestCase {
    private var settings: SettingsStore!
    private var profile: PichiMeetingGuestProfile?

    override func setUp() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        // The meeting's page shows the account's cloud status.
        self.profile = try PichiMeetingGuestProfile(composingAccount: true)
        self.settings = try PichiMeetingEnglishSpeechSettings.make()
    }

    func testProcessingAgainIdentifiesTheSpeakersOfARecordingSavedWithoutThem() async throws {
        for kept in [Bool?.none, true, false] {
            let session = self.savedMeeting(speakerLabels: kept)
            let processing = SpeakerRequestRecorder()
            let coordinator = try await self.coordinator(for: session, processing: processing)
            let processed = try await coordinator.retryProcessing(sessionID: session.id, languageCode: session.languageCode)
            XCTAssertEqual(processing.requests, [kept == false ? true : kept], "\(String(describing: kept))")
            // Speakers are recognized with the current model: the files the recording used may be gone.
            XCTAssertEqual(processing.models, [kept == false ? nil : "recorded-model"], "\(String(describing: kept))")
            XCTAssertEqual(processed.recordingASRModel, "recorded-model", "What the recording used stays on record")
            XCTAssertEqual(processed.speakers.map(\.displayName), ["Speaker 1"])
            let stored = try await self.store.load(id: session.id)
            let saved = try XCTUnwrap(stored)
            XCTAssertEqual(saved.speakerLabelsEnabled, kept == false ? true : kept, "The meeting now says that it has speakers")
            XCTAssertEqual(saved.speakers, processed.speakers)
        }
    }

    func testAMeetingThatCouldNotBeProcessedAgainKeepsItsTranscriptWithoutSpeakers() async throws {
        for failure in [CancellationError() as Error, CocoaError(.fileReadCorruptFile)] {
            let session = self.savedMeeting(speakerLabels: false)
            let processing = SpeakerRequestRecorder(failure: failure)
            let coordinator = try await self.coordinator(for: session, processing: processing)
            do {
                _ = try await coordinator.retryProcessing(sessionID: session.id, languageCode: session.languageCode)
                XCTFail("The failure must surface: \(failure)")
            } catch {}
            XCTAssertEqual(processing.requests, [true])
            let stored = try await self.store.load(id: session.id)
            let saved = try XCTUnwrap(stored)
            XCTAssertEqual(saved.speakerLabelsEnabled, false, "\(failure)")
            XCTAssertEqual(saved.transcriptSegments.map(\.text), session.transcriptSegments.map(\.text))
            XCTAssertEqual(saved.state, .completed)
            XCTAssertTrue(MeetingMissingSpeakersNotice.applies(to: saved), "\(failure): the page keeps its offer")
        }
    }

    /// The new transcript was made and could not be saved, so the old one stays, and says what it is.
    func testATranscriptWithSpeakersThatCouldNotBeSavedLeavesTheOldOne() async throws {
        let session = self.savedMeeting(speakerLabels: false)
        let processing = SpeakerRequestRecorder()
        let refusing = ReportingSaveFailingStore(inner: self.store, rejectsSpeakerLabels: true)
        let coordinator = try await self.coordinator(for: session, processing: processing, store: refusing)
        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id, languageCode: session.languageCode)
            XCTFail("The refused save must surface")
        } catch {}
        XCTAssertEqual(processing.requests, [true])
        let stored = try await self.store.load(id: session.id)
        for kept in [try XCTUnwrap(stored), try XCTUnwrap(coordinator.activeSession ?? stored)] {
            XCTAssertEqual(kept.speakerLabelsEnabled, false)
            XCTAssertEqual(kept.speakers, [])
            XCTAssertEqual(kept.transcriptSegments.map(\.text), session.transcriptSegments.map(\.text))
        }
    }

    /// The page says it once: with the button, and not a second time as the older note.
    func testTheOfferTakesThePlaceOfTheOlderNote() async throws {
        let offered = self.savedMeeting(speakerLabels: false)
        var deleted = offered
        deleted.retention.audioDeletedAt = Date()
        for (session, offers) in [(offered, true), (deleted, false)] {
            let page = MeetingTranscriptionCanvas(
                setupDraft: .constant(MeetingTranscriptionSetupDraft(settings: self.settings)), state: .result(session),
                applications: [], microphones: [], readiness: .checking, errorMessage: nil,
                notes: MeetingNotesModel { _, _ in throw CancellationError() },
                onStart: {}, onStop: {}, onRetrySession: { _ in }, onRevealAudio: { _ in }, onRecordAgain: { _ in },
                onCopyTranscript: { _, _ in true }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _, _ in },
                onNameUnknownSegment: { _, _, _ in }, onUndoCorrection: { _ in false }, onRenameSession: { _, _ in },
                onAssignSpeakers: { _, _ in nil }, canUndoCorrection: { _ in false }, isQuiescent: true,
                onRepairSetup: {}, isRetrying: false, onCloseSelection: nil)
            let host = PichiMeetingUIHost(page, size: NSSize(width: 1000, height: 900))
            defer { host.close() }
            func shows(_ identifier: String) -> Bool { AccessibilityTree.element(identifier, under: host.view) != nil }
            let settled = await host.settle(timeout: 3) {
                shows("meeting-identify-speakers") == offers && shows("meeting-speaker-separation-unavailable") == !offers
            }
            XCTAssertTrue(settled, "\(offers)\n\(host.dump())")
        }
    }

    func testTheMeetingPageOffersToIdentifyTheSpeakersAndOpensTheRedoPopup() async throws {
        let session = self.savedMeeting(speakerLabels: false)
        XCTAssertTrue(MeetingMissingSpeakersNotice.applies(to: session))
        for available in [true, false] {
            let host = PichiMeetingUIHost(self.canvas(session, canRedo: available), size: NSSize(width: 1000, height: 900))
            defer { host.close() }
            let shown = await host.settle(timeout: 3) { AccessibilityTree.element("meeting-identify-speakers", under: host.view) != nil }
            XCTAssertTrue(shown, host.dump())
            let button = try XCTUnwrap(AccessibilityTree.element("meeting-identify-speakers", under: host.view))
            AccessibilityTree.press(button)
            let opened = await host.settle(timeout: available ? 3 : 0.5) { host.window.childWindows?.isEmpty == false }
            XCTAssertEqual(opened, available, "While the audio cannot be processed the button does nothing")
            if let popup = host.window.childWindows?.first {
                let content = try XCTUnwrap(popup.contentView)
                let warned = await host.settle(timeout: 3) { AccessibilityTree.element("meeting.redo.losses", under: content) != nil }
                XCTAssertTrue(warned, "The pop-up says what a new transcript replaces")
            }
        }
    }

    func testTheOfferNeedsSavedAudioAndAMeetingWithoutSpeakers() {
        var labelled = self.savedMeeting(speakerLabels: true)
        labelled.processingAttempts[0].diarizationModel = "synthetic-speakers"
        XCTAssertFalse(MeetingMissingSpeakersNotice.applies(to: labelled))
        var deleted = self.savedMeeting(speakerLabels: false)
        deleted.retention.audioDeletedAt = Date()
        XCTAssertFalse(MeetingMissingSpeakersNotice.applies(to: deleted))
        var unfinished = self.savedMeeting(speakerLabels: false)
        unfinished.state = .failed
        XCTAssertFalse(MeetingMissingSpeakersNotice.applies(to: unfinished), "A failed meeting offers its own retry")
    }

    // MARK: - Helpers

    private lazy var root = PichiMeetingUIFixtures.temporaryDirectory("MeetingMissingSpeakers")
    private lazy var store = MeetingSessionStore(rootDirectory: self.root)

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: self.root)
        self.settings = nil
        self.profile?.restore()
    }

    /// Completed, with its audio and one attempt that recognized text alone.
    private func savedMeeting(speakerLabels: Bool?) -> MeetingSession {
        var session = PichiMeetingUIFixtures.withFinalizedAudio(
            PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Synthetic", state: .completed)))
        session.speakers = []
        for index in session.transcriptSegments.indices {
            session.transcriptSegments[index].speakerID = nil
            session.transcriptSegments[index].attributionState = .unassigned
        }
        session.speakerLabelsEnabled = speakerLabels
        session.recordingASRModel = "recorded-model"
        session.processingAttempts = [.init(id: UUID(), startedAt: session.startedAt, completedAt: session.endedAt, stage: .completed,
                                            pipelineVersion: MeetingProcessingPipeline.pipelineVersion, asrProvider: nil, asrModel: nil,
                                            diarizationModel: PichiMeetingProviderFactory.transcriptOnlyDiarizationFingerprint,
                                            lastCompletedTrackID: nil, errorCode: nil)]
        return session
    }

    private func coordinator(for session: MeetingSession, processing: SpeakerRequestRecorder,
                             store: (any MeetingSessionStoring)? = nil) async throws -> MeetingSessionCoordinator {
        try await self.store.create(session)
        let audio = try await self.store.sessionDirectory(for: session.id).appendingPathComponent("tracks/microphone/chunk_0.caf")
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 128).write(to: audio)
        let coordinator = MeetingSessionCoordinator(store: store ?? self.store, capture: PichiMeetingUIStubCapture(), processing: processing,
                                                    audioArbiter: PichiMeetingUIStubArbiter(), settings: self.settings,
                                                    calendarProvider: PichiMeetingUIFakeCalendar(access: .denied),
                                                    isCalendarEnabled: { false })
        await coordinator.ensureRestored()
        return coordinator
    }

    private func canvas(_ session: MeetingSession, canRedo: Bool) -> MeetingResultCanvas {
        MeetingResultCanvas(
            session: session, isQuiescent: true, canUndo: false, notes: MeetingNotesModel { _, _ in throw CancellationError() },
            canRetranscribe: canRedo,
            onCopyTranscript: { _, _ in true }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _ in },
            onEditTranscriptSegments: { _, _ in nil }, onNameUnknownSegment: { _, _ in }, onUndo: { false },
            onRenameSession: { _ in }, onRetranscribe: { _ in }, onAssignSpeakers: { _ in nil }, onClose: nil
        )
    }
}

/// Remembers whether each run was asked for speakers, and gives one speaker when it was.
@MainActor
private final class SpeakerRequestRecorder: MeetingProcessingControlling {
    private(set) var requests: [Bool?] = []
    private(set) var models: [String?] = []
    private let failure: Error?

    init(failure: Error? = nil) { self.failure = failure }

    func process(session: MeetingSession, sessionDirectory _: URL,
                 progress _: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        self.requests.append(session.speakerLabelsEnabled)
        self.models.append(session.recordingASRModel)
        if let failure { throw failure }
        let speaker = MeetingSessionSpeaker(id: UUID(), displayName: "Speaker 1", diarizationClusterID: nil, trackKind: .microphone,
                                            isLocalUser: false, identityCandidates: [])
        var segments = session.transcriptSegments
        for index in segments.indices { segments[index].speakerID = speaker.id; segments[index].attributionState = .assigned }
        return MeetingProcessingResult(speakers: [speaker], segments: segments, attempt: MeetingProcessingAttempt(
            id: UUID(), startedAt: Date(), completedAt: Date(), stage: .completed, pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
            asrProvider: nil, asrModel: nil, diarizationModel: "synthetic-speakers", lastCompletedTrackID: nil, errorCode: nil
        ))
    }
}
