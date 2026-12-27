@testable import FluidVoice_Debug
import XCTest

/// Pichi: names written from the transcript by the Mac's own model (FluidVoice 1.6.14) follow the profile,
/// concealment and language rules of every other use of a meeting's text, and they replace the phrase
/// Pichi chooses without a model.
@MainActor
final class PichiMeetingGeneratedTitleTests: XCTestCase {
    private static let title = "Launch budget review"
    private static let account = MeetingProfileOwnership(
        profileID: "synthetic-account", issuer: "https://identity.invalid/titles", subject: "titles",
        internalUserID: "titles", organizationID: "organization", workspaceID: "workspace"
    )
    private static let spoken = """
    We went through the launch budget for the next quarter and agreed to move two engineers onto the \
    keyboard work, then reviewed the hiring plan, the open bugs from the beta, and who owns the release \
    notes before the ship date on Friday.
    """

    private var directory: URL!
    private var guest: PichiMeetingGuestProfile!

    override func setUp() async throws {
        self.directory = PichiMeetingUIFixtures.temporaryDirectory("PichiMeetingGeneratedTitleTests")
        // Guest mode: a meeting in an ownerless store belongs to the guest profile.
        self.guest = try PichiMeetingGuestProfile()
    }

    override func tearDown() async throws {
        self.guest.restore()
        try? FileManager.default.removeItem(at: self.directory)
    }

    func testTitleGeneratorFailureCannotPutAProviderReplyInTheLog() async {
        let result = await MeetingTitleGeneration.title(for: self.meeting(paragraphs: 8)) { _ in
            throw NSError(domain: "TitleMarker", code: 17, userInfo: [NSLocalizedDescriptionKey: "TranscriptMarker"])
        }
        XCTAssertEqual(result, .failed("other.17"))
    }

    func testANameFromTheTranscriptReplacesTheAutomaticPhraseForGood() async throws {
        let store = MeetingSessionStore(rootDirectory: self.directory)
        // Long enough for Pichi's own phrase, which a saved meeting gets on its first read.
        let meeting = self.meeting(paragraphs: 8)
        try await store.create(meeting)
        let loaded = try await store.load(id: meeting.id)
        let phrased = try XCTUnwrap(loaded)
        XCTAssertNotNil(phrased.automaticTitle)
        XCTAssertTrue(phrased.canTakeGeneratedTitle, "The phrase is not a name anybody gave")

        let model = PichiTitleModel(title: Self.title)
        let coordinator = try PichiMeetingUICoordinators.make(store: store, titleGenerator: model.generator)
        coordinator.nameSavedMeetings()
        try await self.waitUntil("the meeting is named") { try await store.load(id: meeting.id)?.generatedTitle != nil }

        // Another read of the saved meeting does not bring the phrase back.
        let reread = try await store.load(id: meeting.id)
        let named = try XCTUnwrap(reread)
        XCTAssertNil(named.automaticTitle)
        for language in [PichiInterfaceLanguage.english, .russian] {
            XCTAssertEqual(named.displayTitle(language: language), Self.title, "The model's name is never translated")
        }
        XCTAssertEqual(named.generatedTitle?.replacedTitle, phrased.title)
        XCTAssertEqual(named.automaticTitleBase, "Meeting", "Recording again starts from the automatic name")
    }

    func testACalendarEventReplacesTheAutomaticPhraseOnScreen() {
        var meeting = MeetingAutomaticNaming.applying(to: self.meeting(paragraphs: 8))
        XCTAssertNotNil(meeting.automaticTitle)
        let event = PichiMeetingUIFixtures.event("Design review", start: meeting.startedAt)
        meeting.linkCalendarEvent(event, source: .automatic)
        XCTAssertNil(meeting.automaticTitle)
        XCTAssertEqual(meeting.displayTitle, "Design review")
        meeting.unlinkCalendarEvent(declined: true)
        XCTAssertEqual(meeting.defaultTitleBase, "Meeting", "Without the event the meeting is automatically named again")
    }

    func testMeetingsInALanguageTheModelCannotWriteAreNotSentToIt() async throws {
        let store = MeetingSessionStore(rootDirectory: self.directory)
        // The Russian meeting is the newest, so a pass that ignored the language would start with it.
        let russian = self.meeting(languageCode: "ru", hoursAgo: 1)
        let english = self.meeting(hoursAgo: 3)
        try await store.create(russian)
        try await store.create(english)
        let model = PichiTitleModel(title: Self.title)
        let coordinator = try PichiMeetingUICoordinators.make(store: store, titleGenerator: model.generator)

        coordinator.nameSavedMeetings { $0.languageCode == "en" }
        try await self.waitUntil("the English meeting is named") { try await store.load(id: english.id)?.generatedTitle != nil }

        let requests = await model.requests
        XCTAssertEqual(requests, [[Self.spoken]], "Only the English transcript reaches the model")
        let untouched = try await store.load(id: russian.id)
        XCTAssertNil(untouched?.generatedTitle)
        XCTAssertEqual(untouched?.defaultTitleBase, "Meeting", "It keeps its automatic name")
        XCTAssertFalse(AppleIntelligenceMeetingTitler.supports(languageCode: "zz"), "No model writes an unknown language")
        if !AppleIntelligenceMeetingTitler.isSupported {
            XCTAssertFalse(AppleIntelligenceMeetingTitler.supports(languageCode: "en"), "Without the model there is nothing to ask")
        }
    }

    func testAHiddenMeetingIsNeverReadForAName() async throws {
        let cipher = try MeetingRecordingCipher(profileID: Self.account.profileID, key: Data(repeating: 0x42, count: 32))
        let store = MeetingSessionStore(rootDirectory: self.directory, encryptionCipher: cipher)
        var hidden = self.meeting()
        hidden.requiresEncryptedPersistence = true
        // An encrypted meeting never keeps its sound in files, and the store refuses one that says so.
        hidden.audioStorageMode = .memoryOnly
        hidden.profileOwnership = Self.account
        XCTAssertTrue(hidden.isLocalContentConcealed)
        XCTAssertFalse(hidden.canTakeGeneratedTitle)
        XCTAssertFalse(hidden.applyGeneratedTitle(Self.title))
        XCTAssertNil(hidden.generatedTitle)
        let open = self.meeting(hoursAgo: 5)
        try await store.create(hidden)
        try await store.create(open)

        let model = PichiTitleModel(title: Self.title)
        let coordinator = try PichiMeetingUICoordinators.make(store: store, titleGenerator: model.generator)
        coordinator.nameSavedMeetings()
        try await self.waitUntil("the open meeting is named") { try await store.load(id: open.id)?.generatedTitle != nil }
        do {
            _ = try await coordinator.autoGenerateTitle(sessionID: hidden.id)
            XCTFail("A hidden meeting must not be named on request either")
        } catch {
            XCTAssertEqual(error as? MeetingTitleRequestError, .failed)
        }
        let requests = await model.requests
        XCTAssertEqual(requests.count, 1, "The hidden transcript never reaches the model")
        let stored = try await store.load(id: hidden.id)
        XCTAssertEqual(stored?.title, hidden.title)
    }

    func testAProfileSwitchEndsNamingBeforeAnotherProfileOpens() async throws {
        let store = MeetingSessionStore(rootDirectory: self.directory)
        let meeting = self.meeting()
        try await store.create(meeting)
        let model = PichiTitleModel(title: Self.title, answers: false)
        let coordinator = try PichiMeetingUICoordinators.make(store: store, titleGenerator: model.generator)
        coordinator.nameSavedMeetings()
        try await self.waitUntil("the model works") { await model.running == 1 }

        try await coordinator.prepareForPrivateProfileTransition()

        let running = await model.running
        XCTAssertEqual(running, 0, "The switch waits until the model has let the transcript go")
        let stored = try await store.load(id: meeting.id)
        XCTAssertEqual(stored?.title, meeting.title)
        XCTAssertNil(stored?.generatedTitle, "A name made for one profile never lands after the switch")

        coordinator.nameSavedMeetings()
        try await self.waitUntil("naming starts again for the next profile") { await model.requests.count == 2 }
        try await coordinator.prepareForPrivateProfileTransition()
    }

    func testANameForAnotherProfilesMeetingIsRefused() async throws {
        let store = MeetingSessionStore(rootDirectory: self.directory)
        let meeting = self.meeting()
        try await store.create(meeting)
        let model = PichiTitleModel(title: Self.title)
        let coordinator = try PichiMeetingUICoordinators.make(store: store, titleGenerator: model.generator)
        do {
            _ = try await coordinator.autoGenerateTitle(sessionID: meeting.id, expectedOwnership: Self.account)
            XCTFail("A request made for another profile's meeting must be refused")
        } catch {
            XCTAssertEqual(error as? AccountError, .staleOperation)
        }
        let refused = await model.requests
        XCTAssertEqual(refused, [])
        XCTAssertEqual(coordinator.titlesBeingGenerated, [])

        let named = try await coordinator.autoGenerateTitle(sessionID: meeting.id, expectedOwnership: .guest)
        XCTAssertEqual(named.title, Self.title, "Its own profile's request works")
    }

    /// The calendar may replace a name the model wrote. Once the user typed that same name, it may not.
    func testANameTypedWhileTheMeetingIsTranscribedAgainIsTheUsers() async throws {
        let store = MeetingSessionStore(rootDirectory: self.directory)
        var meeting = self.meeting()
        XCTAssertTrue(meeting.applyGeneratedTitle(Self.title))
        try await store.create(meeting)
        try await self.writeAudio(of: meeting, in: store)
        let processing = PichiMeetingUIStubProcessing()
        processing.isHeld = true
        let coordinator = try PichiMeetingUICoordinators.make(store: store, processing: processing)

        let retry = Task { try await coordinator.retryProcessing(sessionID: meeting.id) }
        try await self.waitUntil("the meeting is transcribed again") { coordinator.isPipelineSession(meeting.id) }
        let renamed = try await coordinator.renameSession(sessionID: meeting.id, to: Self.title)
        XCTAssertNil(renamed.generatedTitle)
        processing.finish()
        _ = try await retry.value

        let loaded = try await store.load(id: meeting.id)
        let saved = try XCTUnwrap(loaded)
        XCTAssertEqual(saved.title, Self.title)
        XCTAssertNil(saved.generatedTitle)
        XCTAssertFalse(saved.isShowingGeneratedTitle)
    }

    /// The model may still be at work when the meeting is transcribed again. The name typed meanwhile is newer.
    func testANameTypedDuringAnotherTranscriptionOutlastsTheModels() async throws {
        let store = MeetingSessionStore(rootDirectory: self.directory)
        let meeting = self.meeting()
        try await store.create(meeting)
        try await self.writeAudio(of: meeting, in: store)
        let processing = PichiMeetingUIStubProcessing()
        processing.isHeld = true
        let model = PichiTitleModel(title: Self.title, isHeld: true)
        let coordinator = try PichiMeetingUICoordinators.make(store: store, processing: processing, titleGenerator: model.generator)

        let naming = Task { try await coordinator.autoGenerateTitle(sessionID: meeting.id) }
        try await self.waitUntil("the model works") { await model.running == 1 }
        let retry = Task { try await coordinator.retryProcessing(sessionID: meeting.id) }
        try await self.waitUntil("the meeting is transcribed again") { coordinator.isPipelineSession(meeting.id) }
        _ = try await coordinator.renameSession(sessionID: meeting.id, to: "Typed by hand")
        await model.release()
        let shown = try await naming.value
        XCTAssertEqual(shown.title, "Typed by hand", "The page keeps the name the user sees")
        processing.finish()
        _ = try await retry.value

        let saved = try await store.load(id: meeting.id)
        XCTAssertEqual(saved?.title, "Typed by hand")
        XCTAssertNil(saved?.generatedTitle)
    }

    func testTheReasonForNoNameFollowsTheInterfaceLanguage() {
        let errors: [(MeetingTitleRequestError, String, String)] = [
            (.tooShort, "This meeting is too short to name.", "Встреча слишком короткая, чтобы дать ей название."),
            (.unavailable, "Turn on Apple Intelligence in System Settings to name meetings.",
             "Чтобы давать встречам названия, включите Apple Intelligence в системных настройках."),
            (.failed, "Couldn't make a title. Try again.", "Не удалось придумать название. Повторите попытку."),
        ]
        for (error, english, russian) in errors {
            PichiInterfaceLanguageOverride.run(.english) { XCTAssertEqual(error.localizedDescription, english) }
            PichiInterfaceLanguageOverride.run(.russian) { XCTAssertEqual(error.localizedDescription, russian) }
        }
    }

    /// A finished, automatically named meeting with enough words to say what it was about.
    private func meeting(languageCode: String = "en", paragraphs: Int = 1, hoursAgo: Double = 2) -> MeetingSession {
        let startedAt = Date(timeIntervalSinceNow: -hoursAgo * 3600)
        var session = MeetingSession(
            configuration: MeetingCaptureConfiguration(
                mode: .inRoom, title: "Meeting", languageCode: languageCode,
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic", displayName: "Mic"), timestampDefaultTitle: true
            ),
            startedAt: startedAt, timebase: PichiMeetingUIFixtures.timebase
        )
        session.state = .completed
        session.endedAt = startedAt.addingTimeInterval(MeetingAutomaticNaming.minimumDuration)
        let texts = Array(repeating: Self.spoken, count: paragraphs)
        return PichiMeetingUIFixtures.withFinalizedAudio(PichiMeetingUIFixtures.withTranscript(session, texts: texts))
    }

    private func writeAudio(of session: MeetingSession, in store: MeetingSessionStore) async throws {
        let directory = try await store.sessionDirectory(for: session.id)
        for chunk in session.audioTracks.flatMap(\.chunks) {
            let file = chunk.fileURL(relativeTo: directory)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 7, count: Int(chunk.byteCount)).write(to: file)
        }
    }

    private func waitUntil(_ what: String, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting until \(what)")
    }
}

/// Stands in for Apple's on-device model. It answers at once, when a test lets it, or never until it is cancelled.
private actor PichiTitleModel {
    private let title: String
    private let answers: Bool
    private var isHeld: Bool
    private(set) var requests: [[String]] = []
    private(set) var running = 0

    init(title: String, answers: Bool = true, isHeld: Bool = false) {
        self.title = title
        self.answers = answers
        self.isHeld = isHeld
    }

    func release() { self.isHeld = false }

    nonisolated var generator: MeetingTitleGenerator {
        { lines in try await self.answer(lines) }
    }

    private func answer(_ lines: [String]) async throws -> String {
        self.requests.append(lines)
        self.running += 1
        defer { self.running -= 1 }
        if !self.answers { try await Task.sleep(for: .seconds(60)) }
        while self.isHeld { try await Task.sleep(for: .milliseconds(5)) }
        return self.title
    }
}
