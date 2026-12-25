import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class MeetingZoomSpeakerNamerTests: XCTestCase {
    private let remote = UUID()
    private let owner = UUID()
    private var rosters = MeetingZoomCallRosterStore()
    private let suiteName = "MeetingZoomSpeakerNamerTests-\(UUID().uuidString)"
    private var logs: [String] = []

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: self.suiteName)
        try await super.tearDown()
    }

    func testKnownOwnNameLeavesTheOtherPersonsNameWithoutAnyMute() throws {
        let settings = try self.settings(ownNames: ["имя  а"])
        var session = self.session()
        XCTAssertEqual(self.apply(to: &session, settings: settings, names: ["Имя А", "Имя Б"]), .named)
        XCTAssertEqual(self.speaker(self.remote, in: session)?.displayName, "Имя Б")
        XCTAssertEqual(self.speaker(self.remote, in: session)?.identityCandidates.first?.source, MeetingZoomSpeakerNamer.oneOnOneSource)
        XCTAssertEqual(self.speaker(self.owner, in: session)?.displayName, "Speaker 1")
        XCTAssertEqual(self.speaker(self.owner, in: session)?.isLocalUser, true)
        XCTAssertEqual(self.logs, ["zoom_names outcome=named people=2 own_name_detected=false call_voices=0 microphone_voices=0"])
    }

    func testOtherPersonIsFoundByTheTrackTheirWordsCameFrom() throws {
        let microphone = PichiMeetingUICoordinators.microphoneTrack()
        var application = PichiMeetingUICoordinators.microphoneTrack()
        application.kind = .applicationAudio
        var session = self.session()
        session.audioTracks = [microphone, application]
        session.speakers[0].isLocalUser = false
        session.speakers[1].trackKind = .microphone
        session.transcriptSegments = [self.segment(self.owner, track: microphone.id), self.segment(self.remote, track: application.id)]
        let settings = try self.settings(ownNames: ["Имя А"])
        XCTAssertEqual(self.apply(to: &session, settings: settings, names: ["Имя А", "Имя Б"]), .named)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Имя Б"])
        XCTAssertEqual(self.logs, ["zoom_names outcome=named people=2 own_name_detected=false call_voices=1 microphone_voices=1"])
    }

    func testDetectedOwnNameIsUsedAndRemembered() throws {
        let settings = try self.settings()
        var session = self.session()
        XCTAssertEqual(self.apply(to: &session, settings: settings, names: ["Имя А", "Имя Б"], ownNames: ["Имя А"]), .named)
        XCTAssertEqual(settings.meetingZoomOwnNames, ["Имя А"])
        XCTAssertFalse(self.logs.joined().contains("Имя"))

        var next = self.session()
        XCTAssertEqual(self.apply(to: &next, settings: settings, names: ["Имя А", "Имя В"]), .named)
        XCTAssertEqual(self.speaker(self.remote, in: next)?.displayName, "Имя В")
    }

    func testDetectedOwnNameWorksWhenTheSavedListIsFull() throws {
        let settings = try self.settings(ownNames: ["1", "2", "3", "4", "5"])
        var session = self.session()
        XCTAssertEqual(self.apply(to: &session, settings: settings, names: ["Имя А", "Имя Б"], ownNames: ["Имя А"]), .named)
        XCTAssertEqual(settings.meetingZoomOwnNames, ["1", "2", "3", "4", "5"])
    }

    func testZoomNameSurvivesMarkingTheUsersVoice() throws {
        var session = self.session()
        session.speakers[0].isLocalUser = false
        session.speakers[0].generatedParticipantNumber = 1
        session.speakers[1].generatedParticipantNumber = 2
        XCTAssertEqual(self.apply(to: &session, settings: try self.settings(ownNames: ["Имя А"]), names: ["Имя А", "Имя Б"]), .named)
        try session.setLocalUserSpeaker(id: self.owner, speakerNameFormat: "Speaker %d")
        XCTAssertEqual(self.speaker(self.remote, in: session)?.displayName, "Имя Б")
        XCTAssertEqual(self.speaker(self.owner, in: session)?.isLocalUser, true)
    }

    func testUncertainCallsStayUnnamed() throws {
        let settings = try self.settings(ownNames: ["Имя А"])
        let cases: [(MeetingZoomSpeakerNamer.Outcome, Set<String>, Int)] = [
            (.ownNameUnknown, ["Имя Б", "Имя В"], 2),
            (.notTwoPeople, ["Имя А", "Имя Б", "Имя В"], 3),
            (.notTwoPeople, ["Имя А", "Имя Б", "Имя В"], 2),
            (.notTwoPeople, ["Имя А", "Имя Б"], 3),
            (.notTwoPeople, ["Имя А"], 2),
        ]
        for (outcome, names, count) in cases {
            var session = self.session()
            XCTAssertEqual(self.apply(to: &session, settings: settings, names: names, count: count), outcome)
            XCTAssertEqual(self.speaker(self.remote, in: session)?.displayName, "Speaker 2")
        }
    }

    func testSeveralRemoteVoicesStayUnnamed() throws {
        var session = self.session()
        let second = UUID()
        session.speakers.append(self.makeSpeaker(second, "Speaker 3", .applicationAudio))
        session.transcriptSegments.append(self.segment(second, track: UUID()))
        let settings = try self.settings(ownNames: ["Имя А"])
        XCTAssertEqual(self.apply(to: &session, settings: settings, names: ["Имя А", "Имя Б"]), .notOneVoice)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Speaker 2", "Speaker 3"])
    }

    func testThreePeopleGetTheNamesOfWhoeverWasSpeaking() throws {
        let settings = try self.settings(ownNames: ["Имя А"])
        var session = self.callOfThree()
        XCTAssertEqual(self.apply(to: &session, settings: settings, moments: self.moments), .notTwoPeople)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Имя Б", "Имя В"])
        XCTAssertFalse(self.logs.joined().contains("Имя"))
    }

    func testThreePeopleStayUnnamedWithoutTheUsersNameOrWithASharedName() throws {
        var unknown = self.callOfThree()
        let empty = try self.settings()
        self.apply(to: &unknown, settings: empty, moments: self.moments)
        XCTAssertEqual(unknown.speakers.map(\.displayName), ["Speaker 1", "Speaker 2", "Speaker 3"])

        var shared = self.callOfThree()
        let settings = try self.settings(ownNames: ["Имя А"])
        self.apply(to: &shared, settings: settings, moments: self.moments, shared: ["Имя Б"])
        XCTAssertEqual(shared.speakers.map(\.displayName), ["Speaker 1", "Speaker 2", "Имя В"])
    }

    func testVoiceFromTheMicrophoneDuringTheUsersOutlineBecomesTheUser() throws {
        let settings = try self.settings(ownNames: ["Имя А"])
        var session = self.callOfThree()
        session.speakers[0].isLocalUser = false
        self.apply(to: &session, settings: settings, moments: self.moments)
        XCTAssertEqual(session.speakers.map(\.isLocalUser), [true, false, false])
        XCTAssertEqual(session.speakers.dropFirst().map(\.displayName), ["Имя Б", "Имя В"])
        XCTAssertTrue(self.logs.contains("call_user you=true microphone_voices=1"))
        XCTAssertFalse(self.logs.joined().contains("Имя"))
    }

    func testTwoEqualMicrophoneVoicesDuringTheUsersOutlineMarkNobody() throws {
        let settings = try self.settings(ownNames: ["Имя А"])
        var session = self.callOfThree()
        session.speakers[0].isLocalUser = false
        let second = UUID()
        session.speakers.append(self.makeSpeaker(second, "Speaker 4", .microphone))
        session.transcriptSegments[0].end = MeetingMediaTime(value: 5000, timescale: 1000)
        session.transcriptSegments.append(self.segment(second, track: session.audioTracks[0].id, seconds: 5..<9))
        self.apply(to: &session, settings: settings, moments: self.moments)
        XCTAssertFalse(session.speakers.contains(where: \.isLocalUser))
        XCTAssertTrue(self.logs.contains("call_user you=false microphone_voices=2"))
    }

    func testOnlyOpenMicrophoneOfTheUserAlsoMarksThem() throws {
        let settings = try self.settings(ownNames: ["Имя А"])
        var session = self.callOfThree()
        session.speakers[0].isLocalUser = false
        let alone = [MeetingZoomSpeakingMoment(start: 100, end: 110, framed: nil, openMicrophones: ["Имя А"])]
        self.apply(to: &session, settings: settings, moments: alone)
        XCTAssertEqual(session.speakers.map(\.isLocalUser), [true, false, false])
    }

    func testAnotherPersonHeardThroughTheMicrophoneIsNotTheUser() throws {
        let settings = try self.settings(ownNames: ["Имя А"])
        var session = self.callOfThree()
        session.speakers[0].isLocalUser = false
        let other = [MeetingZoomSpeakingMoment(start: 100, end: 110, framed: "Имя Б", openMicrophones: ["Имя А"])]
        self.apply(to: &session, settings: settings, moments: other)
        XCTAssertEqual(session.speakers.map(\.isLocalUser), [false, false, false])
        XCTAssertTrue(self.logs.contains("call_user you=false microphone_voices=1"))
    }

    func testNamesakeHeardFromTheCallGetsTheirNameAndIsNotTheUser() throws {
        let settings = try self.settings(ownNames: ["Имя Б"])
        var session = self.callOfThree()
        self.apply(to: &session, settings: settings, moments: self.moments)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Имя Б", "Имя В"])
        XCTAssertTrue(self.logs.contains { $0.hasPrefix("zoom_names ") && $0.hasSuffix(" saved_name_rejected=true") })
        XCTAssertFalse(self.logs.joined().contains("Имя"))
    }

    func testNamesakeInACallOfTwoLeavesTheOtherVoiceUnnamed() throws {
        let settings = try self.settings(ownNames: ["Имя Б"])
        var session = self.callOfThree()
        session.transcriptSegments.removeLast()
        self.rosters = MeetingZoomCallRosterStore()
        self.rosters.add(MeetingZoomCallRoster(
            startedAt: session.startedAt,
            endedAt: session.startedAt.addingTimeInterval(30),
            names: ["Имя А", "Имя Б"],
            largestCount: 2,
            moments: [MeetingZoomSpeakingMoment(start: 110, end: 120, framed: nil, openMicrophones: ["Имя Б"])]
        ))
        let outcome = MeetingZoomSpeakerNamer.applyNames(to: &session, settings: settings, rosters: self.rosters) { self.logs.append($0) }
        XCTAssertEqual(outcome, .ownNameUnknown)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Speaker 2", "Speaker 3"])
    }

    func testNameSeenAsTheUsersInTheCallIsNotRejected() throws {
        let settings = try self.settings()
        var session = self.callOfThree()
        self.rosters = MeetingZoomCallRosterStore()
        self.rosters.add(MeetingZoomCallRoster(
            startedAt: session.startedAt,
            endedAt: session.startedAt.addingTimeInterval(30),
            names: ["Имя А", "Имя Б", "Имя В"],
            largestCount: 3,
            ownNames: ["Имя Б"],
            moments: self.moments
        ))
        MeetingZoomSpeakerNamer.applyNames(to: &session, settings: settings, rosters: self.rosters) { self.logs.append($0) }
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Speaker 2", "Имя В"])
        XCTAssertFalse(self.logs.contains { $0.contains("saved_name_rejected") })
    }

    func testVoiceFromTheUsersMicrophoneNeverGetsAnothersName() throws {
        let settings = try self.settings(ownNames: ["Имя А"])
        var session = self.callOfThree()
        session.speakers[0].isLocalUser = false
        let everyone = [MeetingZoomSpeakingMoment(start: 100, end: 130, framed: "Имя Б", openMicrophones: nil)]
        self.apply(to: &session, settings: settings, moments: everyone)
        XCTAssertEqual(session.speakers[0].displayName, "Speaker 1")
    }

    func testCalendarAndTypedNamesAreKept() throws {
        let settings = try self.settings(ownNames: ["Имя А"])
        var typed = self.session()
        typed.speakers[1].displayName = "Typed"
        typed.speakers[1].usesCustomDisplayName = true
        XCTAssertEqual(self.apply(to: &typed, settings: settings, names: ["Имя А", "Имя Б"]), .alreadyNamed)
        XCTAssertEqual(typed.speakers[1].displayName, "Typed")

        var calendar = self.session()
        calendar.speakers[1].displayName = "Invitee"
        calendar.speakers[1].identityCandidates = [MeetingIdentityCandidate(
            id: UUID(),
            displayName: "Invitee",
            source: MeetingCalendarSpeakerNamer.oneOnOneSource,
            rejected: false,
            confirmedAt: nil
        )]
        XCTAssertEqual(self.apply(to: &calendar, settings: settings, names: ["Имя А", "Имя Б"]), .alreadyNamed)
        XCTAssertEqual(calendar.speakers[1].displayName, "Invitee")
    }

    func testMissingRosterChangesNothing() throws {
        var session = self.session()
        let outcome = MeetingZoomSpeakerNamer.applyNames(
            to: &session,
            settings: try self.settings(ownNames: ["Имя А"]),
            rosters: self.rosters,
            logger: { self.logs.append($0) }
        )
        XCTAssertEqual(outcome, .noRoster)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Speaker 2"])
        XCTAssertTrue(self.logs.isEmpty)
    }

    func testRostersBelongToTheirRecordingAndAreBounded() {
        let start = Date(timeIntervalSince1970: 1000)
        for index in 0...MeetingZoomCallRosterStore.limit {
            let begin = start.addingTimeInterval(Double(index) * 100)
            self.rosters.add(MeetingZoomCallRoster(startedAt: begin, endedAt: begin.addingTimeInterval(50), names: ["\(index)"]))
        }
        XCTAssertNil(self.rosters.roster(from: start, to: start.addingTimeInterval(60)), "The oldest one is dropped")
        XCTAssertEqual(self.rosters.roster(from: start.addingTimeInterval(90), to: start.addingTimeInterval(160))?.names, ["1"])
        let joined = self.rosters.roster(from: start.addingTimeInterval(190), to: start.addingTimeInterval(360))
        XCTAssertEqual(joined?.names, ["2", "3"])
    }

    func testOwnNamesAreTrimmedUniqueLimitedAndRemovable() throws {
        let settings = try self.settings()
        XCTAssertFalse(settings.addMeetingZoomOwnName("  "))
        XCTAssertTrue(settings.addMeetingZoomOwnName(" Имя А "))
        XCTAssertFalse(settings.addMeetingZoomOwnName("имя а"))
        for index in 1..<SettingsStore.maximumMeetingZoomOwnNames {
            XCTAssertTrue(settings.addMeetingZoomOwnName("Name \(index)"))
        }
        XCTAssertFalse(settings.addMeetingZoomOwnName("One more"))
        settings.removeMeetingZoomOwnName("Имя А")
        XCTAssertEqual(settings.meetingZoomOwnNames, ["Name 1", "Name 2", "Name 3", "Name 4"])
    }

    func testSettingsButtonsAddAndRemoveNames() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let settings = try self.settings(ownNames: ["Имя А"])
        let host = PichiMeetingUIHost(MeetingZoomOwnNamesSettings(settings: settings), size: NSSize(width: 420, height: 260))
        defer { host.close() }
        func draft() -> String? { host.descendants(NSTextField.self).first(where: \.isEditable)?.stringValue }
        func press(_ title: String) async throws {
            let label = AppLocalization.text(title)
            await host.settle(timeout: 2) { !host.centers(ofControlsLabelled: label).isEmpty }
            host.click(try XCTUnwrap(host.centers(ofControlsLabelled: label).first, "No button \(title)"))
            await host.settle(timeout: 0.2)
        }
        await host.settle(timeout: 2) { draft() != nil }
        let field = try XCTUnwrap(host.descendants(NSTextField.self).first(where: \.isEditable))
        try host.type("имя а", into: field)
        await host.settle(timeout: 0.2)
        try await press("Add")
        XCTAssertEqual(settings.meetingZoomOwnNames, ["Имя А"])
        XCTAssertEqual(draft(), "имя а", "A name that was not added stays in the field")

        try host.type("Имя Б", into: try XCTUnwrap(host.descendants(NSTextField.self).first(where: \.isEditable)))
        await host.settle(timeout: 0.2)
        try await press("Add")
        XCTAssertEqual(settings.meetingZoomOwnNames, ["Имя А", "Имя Б"])
        let cleared = await host.settle(timeout: 2) { draft()?.isEmpty == true }
        XCTAssertTrue(cleared)

        try await press("Remove")
        XCTAssertEqual(settings.meetingZoomOwnNames, ["Имя Б"])
    }

    func testSettingsFieldSavesTheTypedName() async throws {
        let settings = try self.settings()
        let host = PichiMeetingUIHost(MeetingZoomOwnNamesSettings(settings: settings), size: NSSize(width: 420, height: 220))
        defer { host.close() }
        await host.settle(timeout: 2) { host.descendants(NSTextField.self).contains(where: \.isEditable) }
        let field = try XCTUnwrap(host.descendants(NSTextField.self).first(where: \.isEditable))
        try host.type("Имя А", into: field)
        await host.settle(timeout: 0.2)
        host.pressReturn()
        let saved = await host.settle(timeout: 2) { settings.meetingZoomOwnNames == ["Имя А"] }
        XCTAssertTrue(saved)
        let cleared = await host.settle(timeout: 2) {
            host.descendants(NSTextField.self).first(where: \.isEditable)?.stringValue.isEmpty == true
        }
        XCTAssertTrue(cleared)
    }

    func testFinishedMeetingIsSavedWithTheZoomName() async throws {
        let saved = try await self.finishedMeeting(speakers: self.session().speakers) { started in
            MeetingZoomCallRosterStore.shared.add(MeetingZoomCallRoster(
                startedAt: started.startedAt,
                endedAt: Date(),
                names: ["Имя А", "Имя Б"],
                largestCount: 2
            ))
        }
        XCTAssertEqual(self.speaker(self.remote, in: saved)?.displayName, "Имя Б")
        XCTAssertEqual(self.speaker(self.owner, in: saved)?.displayName, "Speaker 1")
    }

    func testFinishedMeetingIsSavedWithTheNamesOfTheCallPage() async throws {
        var speakers = self.session().speakers
        speakers[0].isLocalUser = false
        let saved = try await self.finishedMeeting(speakers: speakers) { started in
            let timebase = started.timebase
            let origin = Double(timebase.startedHostTime) * Double(timebase.machTimebaseNumerator)
                / Double(timebase.machTimebaseDenominator) / 1_000_000_000
            var timeline = MeetingCallSpeakerTimeline(startedAt: origin, dates: DateInterval(start: started.startedAt, end: Date()))
            timeline.addTurn("Имя А", from: origin + 1, to: origin + 9)
            timeline.addTurn("Имя Б", from: origin + 11, to: origin + 19)
            MeetingCallSpeakerTimelineStore.shared.add(timeline)
        }
        XCTAssertEqual(self.speaker(self.remote, in: saved)?.displayName, "Имя Б")
        XCTAssertEqual(self.speaker(self.owner, in: saved)?.isLocalUser, true)
        XCTAssertNotEqual(self.speaker(self.owner, in: saved)?.displayName, "Имя А")
    }

    private func finishedMeeting(speakers: [MeetingSessionSpeaker], during: (MeetingSession) -> Void) async throws -> MeetingSession {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(self.suiteName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let microphone = PichiMeetingUICoordinators.microphoneTrack()
        var application = PichiMeetingUICoordinators.microphoneTrack()
        application.kind = .applicationAudio
        let capture = PichiMeetingUIStubCapture()
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone, application], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone, application], stoppedAt: Date())
        let store = MeetingSessionStore(rootDirectory: directory)
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: capture,
            processing: NamedVoicesProcessing(speakers: speakers, segments: [
                self.segment(self.owner, track: microphone.id, seconds: 1..<9),
                self.segment(self.remote, track: application.id, seconds: 11..<19),
            ]),
            audioArbiter: PichiMeetingUIStubArbiter(),
            settings: try self.settings(ownNames: ["Имя А"]),
            prepareRegisteredSpeakerResources: { _ in },
            registeredModelsExistOnDisk: { _ in nil },
            calendarProvider: PichiMeetingUIFakeCalendar(access: .denied),
            isCalendarEnabled: { false },
            readCallLink: { _ in nil },
            calendarRetryDelays: []
        )
        let started = try await coordinator.startRecording(configuration: self.configuration)
        during(started)
        _ = try await coordinator.stopAndTranscribe()
        let loaded = try await store.load(id: started.id)
        return try XCTUnwrap(loaded)
    }

    private var configuration: MeetingCaptureConfiguration {
        MeetingCaptureConfiguration(
            mode: .onlineCall,
            title: "Synthetic call",
            applicationAudioScope: .systemAudio,
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
        )
    }

    private func settings(ownNames: [String] = []) throws -> SettingsStore {
        let settings = SettingsStore(
            defaults: try XCTUnwrap(UserDefaults(suiteName: self.suiteName)),
            initializeDesktop: false
        )
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .productionDefault
        for name in ownNames {
            settings.addMeetingZoomOwnName(name)
        }
        return settings
    }

    private func apply(
        to session: inout MeetingSession,
        settings: SettingsStore,
        names: Set<String>,
        count: Int = 2,
        ownNames: Set<String> = []
    ) -> MeetingZoomSpeakerNamer.Outcome {
        self.rosters = MeetingZoomCallRosterStore()
        self.rosters.add(MeetingZoomCallRoster(
            startedAt: session.startedAt,
            endedAt: session.startedAt.addingTimeInterval(30),
            names: names,
            largestCount: count,
            ownNames: ownNames
        ))
        return MeetingZoomSpeakerNamer.applyNames(
            to: &session,
            settings: settings,
            rosters: self.rosters,
            logger: { self.logs.append($0) }
        )
    }

    private let third = UUID()

    private var moments: [MeetingZoomSpeakingMoment] {
        [
            MeetingZoomSpeakingMoment(start: 100, end: 110, framed: "Имя А", openMicrophones: nil),
            MeetingZoomSpeakingMoment(start: 110, end: 120, framed: "Имя Б", openMicrophones: nil),
            MeetingZoomSpeakingMoment(start: 120, end: 130, framed: "Имя В", openMicrophones: nil),
        ]
    }

    private func callOfThree() -> MeetingSession {
        let microphone = PichiMeetingUICoordinators.microphoneTrack()
        var application = PichiMeetingUICoordinators.microphoneTrack()
        application.kind = .applicationAudio
        var session = self.session()
        session.timebase = MeetingTimebaseMetadata(
            startedHostTime: 100_000_000_000,
            machTimebaseNumerator: 1,
            machTimebaseDenominator: 1,
            firstPresentationTime: nil
        )
        session.audioTracks = [microphone, application]
        session.speakers.append(self.makeSpeaker(self.third, "Speaker 3", .applicationAudio))
        session.transcriptSegments = [
            self.segment(self.owner, track: microphone.id, seconds: 1..<9),
            self.segment(self.remote, track: application.id, seconds: 11..<19),
            self.segment(self.third, track: application.id, seconds: 21..<29),
        ]
        return session
    }

    @discardableResult
    private func apply(
        to session: inout MeetingSession,
        settings: SettingsStore,
        moments: [MeetingZoomSpeakingMoment],
        shared: Set<String> = []
    ) -> MeetingZoomSpeakerNamer.Outcome {
        self.rosters = MeetingZoomCallRosterStore()
        self.rosters.add(MeetingZoomCallRoster(
            startedAt: session.startedAt,
            endedAt: session.startedAt.addingTimeInterval(30),
            names: ["Имя А", "Имя Б", "Имя В"],
            largestCount: 3,
            sharedNames: shared,
            moments: moments
        ))
        return MeetingZoomSpeakerNamer.applyNames(
            to: &session,
            settings: settings,
            rosters: self.rosters,
            logger: { self.logs.append($0) }
        )
    }

    private func speaker(_ id: UUID, in session: MeetingSession) -> MeetingSessionSpeaker? {
        session.speakers.first { $0.id == id }
    }

    private func makeSpeaker(_ id: UUID, _ name: String, _ kind: MeetingAudioTrackKind, local: Bool = false) -> MeetingSessionSpeaker {
        MeetingSessionSpeaker(
            id: id,
            displayName: name,
            diarizationClusterID: nil,
            trackKind: kind,
            isLocalUser: local,
            identityCandidates: []
        )
    }

    private func segment(_ speaker: UUID, track: UUID, seconds: Range<Int64> = 0..<1) -> MeetingTranscriptSegment {
        MeetingTranscriptSegment(
            id: UUID(),
            start: MeetingMediaTime(value: seconds.lowerBound * 1000, timescale: 1000),
            end: MeetingMediaTime(value: seconds.upperBound * 1000, timescale: 1000),
            sourceTrackID: track,
            speakerID: speaker,
            text: "hello",
            revision: 0,
            status: .final,
            overlap: .none,
            completeness: .complete,
            isLikelyEcho: false
        )
    }

    private func session() -> MeetingSession {
        var session = MeetingSession(
            configuration: self.configuration,
            timebase: MeetingTimebaseMetadata(
                startedHostTime: 1,
                machTimebaseNumerator: 1,
                machTimebaseDenominator: 1,
                firstPresentationTime: MeetingMediaTime(value: 0, timescale: 1000)
            )
        )
        session.endedAt = session.startedAt.addingTimeInterval(60)
        session.speakers = [
            self.makeSpeaker(self.owner, "Speaker 1", .microphone, local: true),
            self.makeSpeaker(self.remote, "Speaker 2", .applicationAudio),
        ]
        session.transcriptSegments = [self.segment(self.owner, track: UUID()), self.segment(self.remote, track: UUID())]
        return session
    }
}

@MainActor
private final class NamedVoicesProcessing: MeetingProcessingControlling {
    private let speakers: [MeetingSessionSpeaker]
    private let segments: [MeetingTranscriptSegment]

    init(speakers: [MeetingSessionSpeaker], segments: [MeetingTranscriptSegment]) {
        self.speakers = speakers
        self.segments = segments
    }

    func process(
        session _: MeetingSession,
        sessionDirectory _: URL,
        progress _: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        MeetingProcessingResult(
            speakers: self.speakers,
            segments: self.segments,
            attempt: MeetingProcessingAttempt(
                id: UUID(),
                startedAt: Date(),
                completedAt: Date(),
                stage: .completed,
                pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
                asrProvider: nil,
                asrModel: nil,
                diarizationModel: nil,
                lastCompletedTrackID: nil,
                errorCode: nil
            )
        )
    }
}
