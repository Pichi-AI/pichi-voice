@testable import FluidVoice_Debug
import XCTest

@MainActor
final class MeetingCallSpeakerNamerTests: XCTestCase {
    private let owner = UUID()
    private let first = UUID()
    private let second = UUID()

    func testEachVoiceGetsTheNameItSpokeWith() {
        var session = self.session([(self.owner, 0, 4), (self.first, 5, 10), (self.second, 11, 16), (self.first, 17, 20)])
        let named = self.apply(to: &session, [("Имя А", 0, 5), ("Имя Б", 5, 11), ("Имя В", 11, 17), ("Имя Б", 17, 21)], own: "Имя А")
        XCTAssertEqual(named, 2)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Имя Б", "Имя В"])
        XCTAssertEqual(session.speakers[1].identityCandidates.first?.source, MeetingCallSpeakerNamer.source)
        XCTAssertNotEqual(session.speakers[1].usesCustomDisplayName, true)
    }

    func testDoubtfulMatchesStayUnnamed() {
        let cases: [(String, [(String, Double, Double)])] = [
            ("too short", [("Имя Б", 5, 7)]),
            ("two people share the voice", [("Имя Б", 5, 9), ("Имя В", 9, 13)]),
            ("the user's own name", [("Имя А", 5, 15)]),
            ("nobody was marked", [("Имя Б", 30, 40)]),
        ]
        for (label, turns) in cases {
            var session = self.session([(self.first, 5, 15)])
            XCTAssertEqual(self.apply(to: &session, turns, own: "Имя А"), 0, label)
            XCTAssertEqual(session.speakers[1].displayName, "Speaker 2", label)
        }
    }

    func testPairContextSupportsTheSameVoiceAfterAThirdPersonJoinsOnlyWithIndependentMarkers() {
        let local = MeetingCallSpeakerTile(name: "Local", isOwn: true)
        let remote = MeetingCallSpeakerTile(name: "Remote")
        let third = MeetingCallSpeakerTile(name: "Third")
        for variant in ["pair", "noCount", "noOwner", "twoOwners", "ambiguous", "partial", "mixed", "noMarkers", "tooShort", "different", "differentVoice", "duplicate"] {
            var session = self.session([(self.first, 0, 10), (variant == "differentVoice" ? self.second : self.first, 10, 15)])
            if variant != "mixed" {
                session.applicationAudioScope = .selectedApplication
                session.capturedApplication = MeetingApplicationIdentity(bundleIdentifier: "com.google.Chrome", processID: 42, displayName: "Chrome")
            }
            var timeline = MeetingCallSpeakerTimeline()
            var pair = [local, remote]
            switch variant {
            case "noOwner": pair[0].isOwn = false
            case "twoOwners": pair[1].isOwn = true
            case "ambiguous": pair[1].ambiguousSelf = true
            case "partial": pair.append(third)
            case "duplicate": pair[0].name = "Remote"
            default: break
            }
            for second in 0...9 {
                timeline.add(pair, at: Double(100 + second), pairRevision: variant == "noCount" ? nil : 1)
            }
            for second in 10...15 {
                let marked = variant != "noMarkers" && second >= (variant == "tooShort" ? 14 : 11)
                var tiles = [local, remote, third]
                tiles[variant == "different" ? 2 : 1].isSpeaking = marked
                timeline.add(tiles, at: Double(100 + second))
            }
            let count = MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline)
            XCTAssertEqual(count, ["pair", "differentVoice", "different"].contains(variant) ? 1 : 0, variant)
            XCTAssertEqual(session.speakers[1].displayName, variant == "pair" ? "Remote" : "Speaker 2", variant)
            if variant == "differentVoice" { XCTAssertEqual(session.speakers[2].displayName, "Remote") }
            if variant == "different" { XCTAssertEqual(self.spokenNames(session), ["Speaker 2", "Third"]) }
        }
    }

    func testPairCannotBridgePauseOrAmbiguousSpeakerAndNeverSpendsTheMarkerMinimum() {
        let pair = [MeetingCallSpeakerTile(name: "Local", isOwn: true), MeetingCallSpeakerTile(name: "Remote")]
        var timeline = MeetingCallSpeakerTimeline()
        timeline.add(pair, at: 100, pairRevision: 1)
        timeline.add(pair, at: 101, pairRevision: 1)
        timeline.add([], at: 101.1)
        timeline.add(pair, at: 102, pairRevision: 1)
        timeline.add(pair, at: 103, pairRevision: 1)
        var both = pair
        both[0].isSpeaking = true
        both[1].isSpeaking = true
        timeline.add(both, at: 103.2, pairRevision: 1)
        timeline.add(pair, at: 104, pairRevision: 1)
        timeline.add(pair, at: 105, pairRevision: 1)
        XCTAssertEqual(timeline.turns.map(\.start), [100, 102, 104])
        XCTAssertTrue(timeline.turns.allSatisfy { $0.pairContext && $0.end - $0.start == 1 })
        var saved = self.session([(self.first, 0, 5)])
        saved.applicationAudioScope = .selectedApplication
        saved.capturedApplication = .init(bundleIdentifier: "com.google.Chrome", processID: 42, displayName: "Chrome")
        XCTAssertEqual(MeetingCallSpeakerNamer.applyTimeline(to: &saved, timeline: timeline), 0)
    }

    func testTheUsersOwnTileMarksTheirMicrophoneVoice() throws {
        let own = MeetingCallSpeakerTile(name: "Имя А", isOwn: true, isSpeaking: true)
        let quiet = MeetingCallSpeakerTile(name: "Имя А", isOwn: true)
        let other = MeetingCallSpeakerTile(name: "Имя Б", isSpeaking: true)
        for variant in ["own", "unnamedTile", "short", "partly", "otherTile", "ambiguous", "twoOwn", "typed", "corrected", "known", "echo", "private"] {
            var session = self.session([(self.owner, 0, 10), (self.first, 11, 16)])
            session.speakers[0].isLocalUser = variant == "known"
            var tile = own
            switch variant {
            case "unnamedTile": tile.name = nil
            case "ambiguous": tile.ambiguousSelf = true
            case "otherTile": tile = other
            case "typed": session.speakers[0].displayName = "Typed"; session.speakers[0].usesCustomDisplayName = true
            case "corrected": session.transcriptSegments[0].isUserSpeakerAssigned = true
            case "echo": session.transcriptSegments[0].isLikelyEcho = true
            case "private": session.piiRedactionEnabled = true
            default: break
            }
            let marked = variant == "short" ? 0...2 : (variant == "partly" ? 0...3 : 0...10)
            var timeline = MeetingCallSpeakerTimeline()
            for second in marked {
                timeline.add(variant == "twoOwn" ? [tile, quiet] : [tile, .init(name: "Имя Б")], at: Double(100 + second))
            }
            MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline)
            XCTAssertEqual(session.speakers[0].isLocalUser, ["own", "unnamedTile", "known"].contains(variant), variant)
            XCTAssertFalse(session.speakers[1].isLocalUser, variant)
            if variant == "typed" { XCTAssertEqual(session.speakers[0].displayName, "Typed") }
        }
    }

    func testTwoVoicesAtOneMicrophoneStayAnonymousAndCrosstalkIsNotCounted() {
        let mine = UUID()
        func marked(_ parts: [(UUID, Int64, Int64)], _ change: (inout MeetingSession) -> Void = { _ in }) -> [UUID] {
            var session = self.session(parts)
            session.speakers[0].isLocalUser = false
            var second = session.speakers[0]
            second.id = mine
            second.generatedParticipantNumber = 4
            session.speakers.append(second)
            for index in session.transcriptSegments.indices where session.transcriptSegments[index].speakerID == mine {
                session.transcriptSegments[index].sourceTrackID = session.audioTracks[0].id
            }
            change(&session)
            var timeline = MeetingCallSpeakerTimeline()
            for second in 0...20 { timeline.add([.init(isOwn: true, isSpeaking: true), .init(name: "Имя Б")], at: Double(100 + second)) }
            MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline)
            return session.speakers.filter(\.isLocalUser).map(\.id)
        }
        XCTAssertEqual(marked([(self.owner, 0, 10), (mine, 10, 20)]), [])
        XCTAssertEqual(marked([(self.owner, 0, 2), (mine, 2, 20)]), [], "A guest who talks more is not the user.")
        XCTAssertEqual(marked([(self.owner, 0, 1), (mine, 2, 20)]) { $0.transcriptSegments[0].end = .init(value: 400, timescale: 1000) }, [mine])
        XCTAssertEqual(marked([(self.owner, 0, 10), (self.owner, 30, 50)]) { $0.transcriptSegments[1].overlap = .overlapsOtherTrack }, [self.owner])
    }

    func testTheOnlyOtherTileNamesTheOnlyRemoteVoice() {
        let own = MeetingCallSpeakerTile(name: "Имя А", isOwn: true)
        let other = MeetingCallSpeakerTile(name: "Имя Б", isOnlyOther: true)
        for variant in ["two", "unnamedOwn", "thirdTile", "slowThirdTile", "sameNames", "anotherPerson", "secondVoice", "systemAudio", "short", "muted"] {
            var session = self.session(variant == "secondVoice" ? [(self.first, 0, 10), (self.second, 10, 15)] : [(self.first, 0, 10)])
            if variant != "systemAudio" {
                session.applicationAudioScope = .selectedApplication
                session.capturedApplication = .init(bundleIdentifier: "us.zoom.xos", processID: 42, displayName: "Zoom")
            }
            var timeline = MeetingCallSpeakerTimeline()
            for second in variant == "short" ? 0...2 : 0...10 {
                var tiles = [own, other]
                if variant == "unnamedOwn" { tiles[0].name = nil }
                if variant == "muted" { tiles[1].isOnlyOther = second < 4 }
                timeline.add(tiles, at: Double(100 + second))
            }
            if variant == "thirdTile" { timeline.add([own, other, .init()], at: 130) }
            if variant == "slowThirdTile" { timeline.addPresence([own, other, .init(name: "Имя В", isSpeaking: true)], at: 130) }
            if variant == "sameNames" { timeline.add([own, .init(name: "Имя А")], at: 130) }
            if variant == "anotherPerson" { timeline.add([own, .init(name: "Имя В")], at: 130) }
            let count = MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline)
            XCTAssertEqual(count, ["two", "unnamedOwn"].contains(variant) ? 1 : 0, variant)
            XCTAssertEqual(session.speakers[1].displayName, count == 1 ? "Имя Б" : "Speaker 2", variant)
        }
    }

    func testTheOnlyOtherTileNeverHidesTheMarkersOfALaterPerson() {
        var session = self.session([(self.first, 3, 14)])
        session.applicationAudioScope = .selectedApplication
        session.capturedApplication = .init(bundleIdentifier: "us.zoom.xos", processID: 42, displayName: "Zoom")
        var timeline = MeetingCallSpeakerTimeline()
        let own = MeetingCallSpeakerTile(name: "Имя А", isOwn: true)
        for second in 0...4 { timeline.add([own, .init(name: "Имя Б", isOnlyOther: true)], at: Double(100 + second)) }
        for second in 5...14 { timeline.add([own, .init(name: "Имя Б"), .init(name: "Имя В", isSpeaking: true)], at: Double(100 + second)) }
        XCTAssertEqual(MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline), 1)
        XCTAssertEqual(session.speakers[1].displayName, "Имя В")
    }

    func testShortMatchDoesNotNameALongVoice() {
        var session = self.session([(self.first, 5, 45)])
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 5, 10)], own: "Имя А"), 0)
        XCTAssertEqual(session.speakers[1].displayName, "Speaker 2")
    }

    func testNameSharedByTwoTilesIsNotUsed() {
        var session = self.session([(self.first, 5, 15)])
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 5, 15)], own: "Имя А", shared: "Имя Б"), 0)
        XCTAssertEqual(session.speakers[1].displayName, "Speaker 2")
    }

    func testTypedConfirmedCalendarAndOwnerNamesAreKept() {
        var session = self.session([(self.first, 5, 15), (self.second, 16, 26)])
        session.speakers[1].displayName = "Typed"
        session.speakers[1].usesCustomDisplayName = true
        session.speakers[2].displayName = "Invitee"
        session.speakers[2].identityCandidates = [MeetingIdentityCandidate(
            id: UUID(),
            displayName: "Invitee",
            source: MeetingCalendarSpeakerNamer.oneOnOneSource,
            rejected: false,
            confirmedAt: Date()
        )]
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 5, 15), ("Имя В", 16, 26)], own: "Имя А"), 0)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Typed", "Invitee"])
    }

    func testConfirmedTilesOverrideOnlyAnUnconfirmedLoneInvitee() throws {
        let me = try XCTUnwrap(MeetingCalendarAttendee(url: "mailto:me@example.invalid", name: "Owner",
            isCurrentUser: true, isOrganizer: true, response: .accepted))
        let guest = try XCTUnwrap(MeetingCalendarAttendee(url: "mailto:guest@example.invalid", name: "Guest",
            isCurrentUser: false, isOrganizer: false, response: .accepted))
        var original = self.session([(self.first, 0, 10)])
        original.calendarLink = .init(event: .init(id: "event", calendarID: "calendar", title: "Call",
            start: original.startedAt, end: original.startedAt.addingTimeInterval(60), attendees: [me, guest]), source: .automatic)
        var call = original
        MeetingCalendarSpeakerNamer.applyNames(to: &call)
        XCTAssertEqual(call.speakers[1].displayName, "Guest")
        XCTAssertEqual(self.apply(to: &call, [("Guest", 0, 10)], own: nil), 0)
        XCTAssertTrue(MeetingCalendarSpeakerNamer.isCalendarNamed(call.speakers[1]))
        XCTAssertEqual(self.apply(to: &call, [("Substitute", 0, 2)], own: nil), 0)
        XCTAssertEqual(call.speakers[1].displayName, "Guest")
        XCTAssertEqual(self.apply(to: &call, [("Substitute", 0, 10)], own: nil), 1)
        XCTAssertEqual(call.speakers[1].displayName, "Substitute")
        XCTAssertEqual(call.speakers[1].identityCandidates.map(\.source), [MeetingCallSpeakerNamer.source])
        var manuallyNamed = original
        try manuallyNamed.renameSpeaker(id: self.first, to: "Chosen")
        MeetingCalendarSpeakerNamer.applyNames(to: &manuallyNamed)
        XCTAssertEqual(self.apply(to: &manuallyNamed, [("Substitute", 0, 10)], own: nil), 0)
        XCTAssertEqual(manuallyNamed.speakers[1].displayName, "Chosen")
        original.transcriptSegments[0].isUserSpeakerAssigned = true
        MeetingCalendarSpeakerNamer.applyNames(to: &original)
        XCTAssertEqual(self.apply(to: &original, [("Substitute", 0, 10)], own: nil), 0)
        XCTAssertEqual(original.speakers[1].displayName, "Speaker 2")
    }

    func testTwoVoicesUnderOneTileGetItsNameAndDuplicateWordsDoNotCount() {
        var session = self.session([(self.first, 0, 5), (self.second, 5, 10)])
        XCTAssertEqual(self.apply(to: &session, [("One", 0, 10)], own: nil), 2)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "One", "One"])
        session = self.session([(self.first, 0, 5), (self.second, 5, 10)])
        session.speakers[1].displayName = "One"
        session.speakers[1].usesCustomDisplayName = true
        XCTAssertEqual(self.apply(to: &session, [("ONE", 5, 10)], own: nil), 0, "The user gave that name to another voice.")
        session = self.session([(self.first, 0, 2), (self.first, 0, 2)])
        XCTAssertEqual(self.apply(to: &session, [("One", 0, 2)], own: nil), 0)
        session = self.session([(self.first, 0, 10)])
        XCTAssertEqual(self.apply(to: &session, [("One", 0, 6), ("Two", 6, 10)], own: nil), 0)
        XCTAssertEqual(session.transcriptSegments.first?.speakerID, self.first)
        XCTAssertNil(session.transcriptSegments.first?.isUserSpeakerAssigned)
    }

    func testReadingAfterOwnerCorrectionKeepsMatchedNameAndParticipantNumber() throws {
        var session = self.session([(self.first, 0, 5), (self.second, 6, 10)])
        XCTAssertEqual(self.apply(to: &session, [("Remote", 0, 5)], own: nil), 1)
        try session.setLocalUserSpeaker(id: self.second, speakerNameFormat: "Speaker %lld")
        let reopened = try JSONDecoder().decode(MeetingSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(reopened.speakers[1].generatedParticipantNumber, 2)
        XCTAssertNotEqual(reopened.speakers[1].usesCustomDisplayName, true)
        let rows = MeetingTranscriptExporter.displayParagraphs(for: reopened.transcriptSegments, in: reopened)
        let names = Dictionary(uniqueKeysWithValues: reopened.activeSpeakers.map { ($0.id, $0.displayName) })
        let label = MeetingTranscriptExporter.captionLabel(for: try XCTUnwrap(rows.first), in: reopened, speakerNames: names)
        XCTAssertEqual(label, "Remote")
    }

    func testManualCorrectionWinsBeforeAndAfterAutomaticNaming() throws {
        var session = self.session([(self.first, 5, 15), (self.second, 15, 25)])
        session.transcriptSegments[0].isUserSpeakerAssigned = true
        let turns = [("First", 5.0, 15.0), ("Second", 15.0, 25.0)]
        XCTAssertEqual(self.apply(to: &session, turns, own: nil), 1)
        XCTAssertEqual(session.speakers[1].displayName, "Speaker 2")
        try session.renameSpeaker(id: self.second, to: "Correction")
        XCTAssertEqual(self.apply(to: &session, turns, own: nil), 0)
        XCTAssertEqual(session.speakers[2].displayName, "Correction")
        XCTAssertEqual(session.speakers[2].usesCustomDisplayName, true)
    }

    func testPrivacyEchoUncertainTimingAndMissingTrackStayAnonymous() {
        let mutations: [(inout MeetingSession) -> Void] = [
            { $0.piiRedactionEnabled = true }, { $0.maskSavedVoices = true }, { $0.audioStorageMode = .memoryOnly },
            { $0.speakerLabelsEnabled = false }, { $0.transcriptSegments[0].isLikelyEcho = true },
            { $0.transcriptSegments[0].attributionState = .timingUncertain },
            { $0.transcriptSegments[0].overlap = .overlapsOtherTrack },
            { $0.speakers[1].identityIsProvisional = true }, { $0.speakers[1].generatedParticipantNumber = nil },
            { $0.transcriptSegments[0].sourceTrackID = UUID() }, { $0.transcriptSegments[0].status = .provisional },
            { $0.transcriptSegments[0].sourceTrackID = $0.audioTracks[0].id },
        ]
        for (index, mutate) in mutations.enumerated() {
            var session = self.session([(self.first, 5, 15)])
            mutate(&session)
            XCTAssertEqual(self.apply(to: &session, [("Remote", 5, 15)], own: nil), 0, "case \(index)")
        }
    }

    func testOnlyOriginalRecordingCanConsumeBoundTimelineOnce() async {
        var session = self.session([(self.first, 0, 5)])
        var another = session
        another.id = UUID()
        var wrongOwner = session
        wrongOwner.profileOwnership = .guest
        let clock = CallTileClock()
        let monitor = MeetingCallSpeakerMonitor(sessionID: session.id, clock: { clock.now })
        for second in 0...5 {
            clock.set(100 + Double(second))
            monitor.request { [MeetingCallSpeakerTile(name: "Voice", isSpeaking: true)] }
            await monitor.joinCurrentRead()
        }
        await monitor.stop()
        let naming = monitor.naming(for: session.id)
        naming(&wrongOwner)
        XCTAssertEqual(wrongOwner.speakers[1].displayName, "Speaker 2")
        naming(&another)
        XCTAssertEqual(another.speakers[1].displayName, "Speaker 2")
        naming(&session)
        XCTAssertEqual(session.speakers[1].displayName, "Voice")
        XCTAssertNil(monitor.takeTimeline())
        session.speakers[1].identityCandidates = []
        session.speakers[1].displayName = "Speaker 2"
        naming(&session)
        XCTAssertEqual(session.speakers[1].displayName, "Speaker 2")
    }

    func testStopCancelsPendingReadAndRejectsLateAndFutureResults() async {
        let pending = AsyncStream<Void>.makeStream()
        let started = AsyncStream<Void>.makeStream()
        let monitor = MeetingCallSpeakerMonitor(sessionID: UUID())
        monitor.request {
            started.continuation.yield()
            for await _ in pending.stream { break }
            return [.init(name: "Late", isSpeaking: true)]
        }
        for await _ in started.stream { break }
        await monitor.stop()
        pending.continuation.finish()
        started.continuation.finish()
        monitor.request { XCTFail("A retired observation restarted"); return [] }
        await monitor.joinCurrentRead()
        XCTAssertNil(monitor.takeTimeline())
    }

    func testProfileOptInIsFrozenBeforeObservationAndRespectsPrivacy() throws {
        let suite = "MeetingCallSpeakerNamerTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        let original = MeetingTranscriptionSetupDraft(settings: settings)
        XCTAssertFalse(original.useCallSpeakerNames)
        var draft = original
        draft.useCallSpeakerNames = true
        draft.saveCallObservationChanges(from: original, to: settings)
        let reopened = SettingsStore(defaults: defaults, initializeDesktop: false)
        XCTAssertTrue(MeetingTranscriptionSetupDraft(settings: reopened).useCallSpeakerNames)
        let unnamed = MeetingTranscriptionSetupDraft(settings: reopened)
        var renamed = unnamed
        renamed.callOwnNames = " Last, First ;; https://example.invalid; Nick"
        renamed.saveCallObservationChanges(from: unnamed, to: reopened)
        XCTAssertEqual(MeetingTranscriptionSetupDraft(settings: reopened).callOwnNames, renamed.callOwnNames)
        var config = MeetingCaptureConfiguration(mode: .onlineCall, title: "Test", applicationAudioScope: .systemAudio,
            microphone: .init(captureDeviceID: "fixture", displayName: "Mic"))
        XCTAssertFalse(MeetingCallSpeakerMonitor.enabled(for: config))
        reopened.applyCallObservation(to: &config)
        XCTAssertEqual(MeetingCallSpeakerMonitor.ownNames(in: config.callOwnNames ?? ""), ["Last, First", "Nick"])
        reopened.meetingUseCallSpeakerNames = false
        XCTAssertTrue(MeetingCallSpeakerMonitor.enabled(for: config))
        let restricted: [(inout MeetingCaptureConfiguration) -> Void] = [
            { $0.followCallMicrophone = false }, { $0.speakerLabelsEnabled = false }, { $0.audioStorageMode = .memoryOnly },
            { $0.piiRedactionEnabled = true }, { $0.maskSavedVoices = true }, { $0.mode = .inRoom },
        ]
        for restrict in restricted {
            var copy = config
            restrict(&copy)
            XCTAssertFalse(MeetingCallSpeakerMonitor.enabled(for: copy))
        }
        reopened.applyCallObservation(to: &config)
        XCTAssertFalse(MeetingCallSpeakerMonitor.enabled(for: config))
        XCTAssertNil(config.callOwnNames)
    }

    func testLongGapMissingReadAndMultipleIndicatorsBreakTurns() {
        let one = MeetingCallSpeakerTile(name: "One", isSpeaking: true)
        var timeline = MeetingCallSpeakerTimeline()
        timeline.add([one], at: 1)
        timeline.add([one], at: 2)
        timeline.add([], at: 2.5)
        timeline.add([one], at: 3)
        timeline.add([one, .init(name: "Two", isSpeaking: true)], at: 3.5)
        timeline.add([one], at: 4)
        timeline.add([one], at: 8)
        timeline.add([one], at: 9)
        XCTAssertEqual(timeline.turns, [
            .init(name: "One", start: 1, end: 2), .init(name: "One", start: 3.5, end: 4), .init(name: "One", start: 8, end: 9),
        ])
    }

    func testAMarkerCoversTheTimeSinceTheReadingBeforeIt() {
        let one = MeetingCallSpeakerTile(name: "One", isSpeaking: true)
        let two = MeetingCallSpeakerTile(name: "Two", isSpeaking: true)
        var timeline = MeetingCallSpeakerTimeline()
        for (time, tile) in [(1.0, one.silent), (2, one), (3, two)] { timeline.add([tile, .init(name: "Three")], at: time) }
        XCTAssertEqual(timeline.turns, [.init(name: "One", start: 1, end: 2), .init(name: "Two", start: 2, end: 3)])
        timeline.interrupt(at: 3.2)
        timeline.add([one], at: 4)
        XCTAssertEqual(timeline.turns.count, 2, "Nothing is known about the time across a pause.")
        XCTAssertTrue(timeline.isInterrupted(from: 3, to: 4))
    }

    // MARK: Dividing a voice

    func testVoiceSharedByPeopleIsDividedByTheirTiles() {
        var session = self.session(self.words(self.first, 5..<10) + self.words(self.first, 11..<16)
            + self.words(self.first, 17..<18) + self.words(self.first, 30..<33))
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 6, 11), ("Имя В", 12, 16.5), ("Имя Б", 17, 19)], own: "Имя А"), 2)
        XCTAssertEqual(self.spokenNames(session), Array(repeating: "Имя Б", count: 5) + Array(repeating: "Имя В", count: 5)
            + ["Имя Б"] + Array(repeating: "Speaker 2", count: 3))
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Speaker 2", "Speaker 3", "Имя Б", "Имя В"])
        XCTAssertEqual(session.speakers.map(\.generatedParticipantNumber), [1, 2, 3, 4, 5])
        XCTAssertEqual(session.speakers.suffix(2).map(\.trackKind), [.applicationAudio, .applicationAudio])
        let rows = MeetingTranscriptExporter.displayParagraphs(for: session.transcriptSegments, in: session)
        let names = Dictionary(uniqueKeysWithValues: session.activeSpeakers.map { ($0.id, $0.displayName) })
        XCTAssertEqual(rows.map { MeetingTranscriptExporter.captionLabel(for: $0, in: session, speakerNames: names) },
                       ["Имя Б", "Имя В", "Имя Б", "Speaker 2"], "The page shows what was divided.")
    }

    func testMostlyOnePersonsVoiceStillGivesTheOtherPersonTheirWords() {
        var session = self.session(self.words(self.first, 5..<17) + self.words(self.first, 18..<22))
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 5, 17), ("Имя В", 18, 22)], own: "Имя А"), 2)
        XCTAssertEqual(self.spokenNames(session), Array(repeating: "Имя Б", count: 12) + Array(repeating: "Имя В", count: 4))
        XCTAssertEqual(session.speakers[1].displayName, "Имя Б")
    }

    func testPeopleTalkingWithoutAPauseAreDividedByWord() {
        var session = self.session(self.words(self.first, 5..<15))
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 5, 9.5), ("Имя В", 11, 15)], own: "Имя А"), 2)
        XCTAssertEqual(self.spokenNames(session), Array(repeating: "Имя Б", count: 5) + Array(repeating: "Имя В", count: 5))
    }

    func testPhraseBeforeAPauseDoesNotGetTheNameMarkedAfterIt() {
        for paused in [false, true] {
            var timeline = self.timeline([("Имя Б", 5, 10)], own: "Имя А")
            if paused { timeline.interrupt(at: 113.2) }
            timeline.add([.init(name: "Имя В")], at: 113.3)
            for time in 114...118 { timeline.add([.init(name: "Имя В", isSpeaking: true)], at: Double(time)) }
            var session = self.session(self.words(self.first, 5..<10) + self.words(self.first, 11..<13) + self.words(self.first, 14..<18))
            XCTAssertEqual(MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline), 2)
            XCTAssertEqual(self.spokenNames(session), Array(repeating: "Имя Б", count: 5)
                + Array(repeating: paused ? "Speaker 2" : "Имя В", count: 2) + Array(repeating: "Имя В", count: 4), "paused=\(paused)")
        }
    }

    func testDividingKeepsManualChoicesAndUnmarkedSpeech() {
        var session = self.session(self.words(self.first, 5..<17) + self.words(self.first, 18..<23) + self.words(self.first, 30..<32))
        session.speakers[1].displayName = "Typed"
        session.speakers[1].usesCustomDisplayName = true
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 5, 17), ("Имя В", 18, 23)], own: "Имя А"), 0, "A named voice stays whole.")
        session = self.session(self.words(self.first, 5..<10) + self.words(self.first, 11..<16))
        session.transcriptSegments[0].isUserSpeakerAssigned = true
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 5, 10), ("Имя В", 11, 16)], own: "Имя А"), 0, "So does one the user corrected.")
        XCTAssertEqual(Set(self.spokenNames(session)), ["Speaker 2"])
    }

    func testWordsOfTheCallUnderAnotherTileAreNotTheUsers() {
        for known in [true, false] {
            var session = self.session(self.words(self.owner, 5..<10) + self.words(self.owner, 11..<16) + self.words(self.owner, 17..<21))
            for index in 5..<14 { session.transcriptSegments[index].sourceTrackID = session.audioTracks[1].id }
            XCTAssertEqual(self.apply(to: &session, [("Имя Б", 11, 16), ("Имя В", 17, 21)], own: known ? "Имя А" : nil), known ? 2 : 0)
            XCTAssertEqual(self.spokenNames(session), Array(repeating: "Speaker 1", count: 5)
                + Array(repeating: known ? "Имя Б" : "Speaker 1", count: 5) + Array(repeating: known ? "Имя В" : "Speaker 1", count: 4))
            XCTAssertEqual(session.speakers.filter(\.isLocalUser).map(\.id), [self.owner])
        }
    }

    // MARK: The user's tile

    func testTheUserIsFoundWhenTheCallDoesNotShowTheirTile() {
        for variant in ["microphone", "alsoFromTheCall", "savedName", "savedNameOfAnother"] {
            var session = self.session([(self.owner, 0, 10), (self.first, 11, 21)])
            session.speakers[0].isLocalUser = false
            var turns = [("Имя А", 0.0, 10.0), ("Имя Б", 11.0, 21.0)]
            if variant == "alsoFromTheCall" { turns = [("Имя А", 0, 21)] }
            if variant == "savedNameOfAnother" { turns = [("Имя А", 11, 21)] }
            let saved = variant.hasPrefix("savedName") ? ["имя  а"] : []
            let named = MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: self.timeline(turns, own: nil), ownNames: saved)
            XCTAssertEqual(named, 1, variant)
            XCTAssertEqual(session.speakers[0].isLocalUser, ["microphone", "savedName"].contains(variant), variant)
            XCTAssertEqual(session.speakers[1].displayName, ["alsoFromTheCall", "savedNameOfAnother"].contains(variant) ? "Имя А" : "Имя Б", variant)
        }
    }

    /// Zoom marks the user's tile while they are alone or in the speaker view, and stops in the gallery.
    func testAViewThatMarkedTheUsersTileDoesNotEndTheSearchForIt() {
        for named in [false, true] {
            var session = self.session([(self.owner, 0, 10), (self.first, 11, 21)])
            session.speakers[0].isLocalUser = false
            var timeline = MeetingCallSpeakerTimeline()
            timeline.add([.init(name: named ? "Имя А" : nil, isOwn: true), .init(name: "Имя Б")], at: 90)
            for second in 0...21 {
                timeline.add([.init(name: "Имя А", isSpeaking: second <= 10), .init(name: "Имя Б", isSpeaking: second > 10), .init(name: "Имя В")],
                             at: Double(100 + second))
            }
            XCTAssertEqual(timeline.knowsOwnTile, named)
            XCTAssertEqual(MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline), 1)
            XCTAssertEqual(session.speakers.map(\.isLocalUser), [true, false, false], "named=\(named)")
            XCTAssertEqual(session.speakers.map(\.displayName).filter { $0.hasPrefix("Имя") }, ["Имя Б"], "The user's own name is not kept")
        }
    }

    func testTurnsBeforeTheCallMarkedTheUsersTileAreTheirs() {
        var timeline = MeetingCallSpeakerTimeline()
        for second in 0...4 { timeline.add([.init(name: "Имя А", isSpeaking: true), .init(name: "Имя Б")], at: Double(second)) }
        timeline.add([.init(name: "Имя А", isOwn: true), .init(name: "Имя Б")], at: 5)
        for second in 6...8 { timeline.add([.init(name: "Имя А", isSpeaking: true), .init(name: "Имя Б")], at: Double(second)) }
        XCTAssertEqual(timeline.ownTurns, [.init(name: "", start: 0, end: 4), .init(name: "", start: 5, end: 8)])
        XCTAssertTrue(timeline.turns.isEmpty)
    }

    func testWithoutTheUsersTileNoWordsMoveToAParticipantWithTheirName() {
        var session = self.session(self.words(self.first, 5..<17) + self.words(self.first, 18..<23))
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 5, 17), ("Имя А", 18, 23)], own: nil), 1)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Имя Б", "Speaker 3"])
    }

    func testAFragmentAndAnEchoAtTheMicrophoneDoNotHideTheUser() {
        for isKnown in [true, false] {
            var session = self.session([(self.owner, 0, 20), (self.second, 21, 23), (self.first, 25, 35)])
            session.speakers[0].isLocalUser = false
            session.speakers[2].trackKind = .microphone
            session.transcriptSegments[1].sourceTrackID = session.audioTracks[0].id
            XCTAssertEqual(self.apply(to: &session, [("Имя А", 0, 20), ("Имя Б", 21, 35)], own: isKnown ? "Имя А" : nil), 1)
            XCTAssertEqual(session.speakers.map(\.isLocalUser), [true, false, false], "known=\(isKnown)")
            XCTAssertEqual(session.speakers[1].displayName, "Имя Б")
        }
    }

    /// Zoom keeps the last remote speaker marked while the user talks.
    func testZoomMarkersNeverNameAMicrophoneVoice() {
        for isNative in [true, false] {
            var session = self.session([(self.owner, 0, 10)])
            session.speakers[0].isLocalUser = false
            var timeline = self.timeline([("Имя Б", 0, 10)], own: "Имя А")
            timeline.marksOnlyCallAudio = isNative
            XCTAssertEqual(MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline), isNative ? 0 : 1)
            XCTAssertEqual(session.speakers[0].displayName, isNative ? "Speaker 1" : "Имя Б")
        }
    }

    func testAGuestBesideTheOnlyOtherPersonStaysUnnamed() {
        for isBrowser in [false, true] {
            var session = self.session([(self.first, 0, 60), (self.second, 61, 66)])
            session.applicationAudioScope = .selectedApplication
            session.capturedApplication = .init(bundleIdentifier: "us.zoom.xos", processID: 42, displayName: "Zoom")
            var timeline = MeetingCallSpeakerTimeline()
            for second in 0...66 {
                timeline.add([.init(name: "Имя А", isOwn: true), .init(name: "Имя Б", isOnlyOther: !isBrowser)],
                             at: Double(100 + second), pairRevision: isBrowser ? 1 : nil)
            }
            XCTAssertEqual(MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline), 1)
            XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Имя Б", "Speaker 3"], "browser=\(isBrowser)")
        }
    }

    func testCallOfTwoWithoutTheUsersTileNeedsToKnowWhichNameIsTheirs() {
        let pair = [MeetingCallSpeakerTile(name: "Имя А", isOnlyOther: true, microphoneOn: true),
                    MeetingCallSpeakerTile(name: "Имя Б", isOnlyOther: true, microphoneOn: true)]
        for variant in ["unknown", "saved", "muted", "bothMuted", "guest"] {
            var session = self.session([(self.owner, 0, 8), (self.first, 9, 19)])
            session.speakers[0].isLocalUser = false
            session.applicationAudioScope = .selectedApplication
            session.capturedApplication = .init(bundleIdentifier: "us.zoom.xos", processID: 42, displayName: "Zoom")
            if variant == "guest" {
                session.transcriptSegments.append(contentsOf: self.session([(self.second, 20, 30)]).transcriptSegments)
                session.transcriptSegments[2].sourceTrackID = session.audioTracks[0].id
            }
            var timeline = MeetingCallSpeakerTimeline()
            var detector = MeetingCallOwnTileDetector()
            for second in 0...19 {
                let isOn = !variant.lowercased().contains("muted") || second < 16
                var tiles = pair
                tiles[0].microphoneOn = isOn
                tiles[0].isOnlyOther = isOn
                if variant == "bothMuted" { tiles[1].microphoneOn = isOn }
                timeline.add(tiles, at: Double(100 + second))
                if let own = detector.observe(tiles, ownMicrophoneOn: isOn) { timeline.recognizeOwn(own) }
            }
            let isKnown = variant != "unknown" && variant != "bothMuted"
            let named = MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline,
                                                              ownNames: ["saved", "guest"].contains(variant) ? ["Имя А"] : [])
            XCTAssertEqual(named, isKnown ? 1 : 0, variant)
            XCTAssertEqual(session.speakers[1].displayName, isKnown ? "Имя Б" : "Speaker 2", variant)
            XCTAssertEqual(session.speakers[0].isLocalUser, isKnown && variant != "guest", variant)
        }
    }

    func testARemarkOfAnotherVoiceDoesNotHideTheOnlyOtherPerson() {
        var session = self.session([(self.first, 0, 20), (self.second, 21, 23)])
        session.applicationAudioScope = .selectedApplication
        session.capturedApplication = .init(bundleIdentifier: "us.zoom.xos", processID: 42, displayName: "Zoom")
        var timeline = MeetingCallSpeakerTimeline()
        for second in 0...23 { timeline.add([.init(isOwn: true), .init(name: "Имя Б", isOnlyOther: true)], at: Double(100 + second)) }
        XCTAssertEqual(MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline), 1)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Имя Б", "Speaker 3"])
    }

    func testAnotherPersonHeardByTheMicrophoneIsNamedAndTheUserIsStillMarked() {
        var session = self.session([(self.owner, 0, 10), (self.first, 11, 21)])
        session.speakers[0].isLocalUser = false
        session.speakers[1].trackKind = .microphone
        session.transcriptSegments[1].sourceTrackID = session.audioTracks[0].id
        var timeline = MeetingCallSpeakerTimeline()
        for second in 0...21 {
            timeline.add([.init(name: "Имя А", isOwn: true, isSpeaking: second <= 10), .init(name: "Имя Б", isSpeaking: second > 10)],
                         at: Double(100 + second))
        }
        XCTAssertEqual(MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline), 1)
        XCTAssertEqual(session.speakers.map(\.isLocalUser), [true, false, false])
        XCTAssertEqual(session.speakers[1].displayName, "Имя Б")
    }

    func testTheLogHoldsCountsAndNoNames() {
        var session = self.session([(self.first, 5, 15)])
        var lines: [String] = []
        let timeline = self.timeline([("Имя Б", 5, 15)], own: "Имя А")
        MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline, ownNames: ["Имя А"]) { lines.append($0) }
        XCTAssertEqual(lines, ["call_names voices=1 remote=1 turns=1 own_turns=0 own_tile=true two=false named=1 mixed=0 moved=0 you=true"])
    }

    private func words(_ speaker: UUID, _ seconds: Range<Int64>) -> [(UUID, Int64, Int64)] {
        seconds.map { (speaker, $0, $0 + 1) }
    }

    private func spokenNames(_ session: MeetingSession) -> [String?] {
        session.transcriptSegments.map { segment in session.speakers.first { $0.id == segment.speakerID }?.displayName }
    }

    private func apply(to session: inout MeetingSession, _ turns: [(String, Double, Double)], own: String?, shared: String? = nil) -> Int {
        MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: self.timeline(turns, own: own, shared: shared))
    }

    private func timeline(_ turns: [(String, Double, Double)], own: String?, shared: String? = nil) -> MeetingCallSpeakerTimeline {
        var timeline = MeetingCallSpeakerTimeline()
        if let own { timeline.add([.init(name: own, isOwn: true)], at: 100) }
        if let shared { timeline.add([.init(name: shared), .init(name: shared.lowercased())], at: 100) }
        for (name, start, end) in turns {
            timeline.add([], at: 100 + start)
            for time in stride(from: start, through: end, by: 0.5) {
                timeline.add([.init(name: name, isSpeaking: true)], at: 100 + time)
            }
        }
        return timeline
    }

    private func session(_ parts: [(UUID, Int64, Int64)]) -> MeetingSession {
        var session = MeetingSession(
            configuration: MeetingCaptureConfiguration(
                mode: .onlineCall,
                title: "Synthetic call",
                applicationAudioScope: .systemAudio,
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
            ),
            timebase: MeetingTimebaseMetadata(
                startedHostTime: 100_000_000_000,
                machTimebaseNumerator: 1,
                machTimebaseDenominator: 1,
                firstPresentationTime: nil
            )
        )
        session.endedAt = session.startedAt.addingTimeInterval(60)
        let kinds: [(UUID, MeetingAudioTrackKind)] = [(self.owner, .microphone), (self.first, .applicationAudio), (self.second, .applicationAudio)]
        session.speakers = kinds.enumerated().map { index, item in
            MeetingSessionSpeaker(
                id: item.0,
                displayName: "Speaker \(index + 1)",
                diarizationClusterID: nil,
                trackKind: item.1,
                isLocalUser: item.1 == .microphone,
                identityCandidates: [], generatedParticipantNumber: index + 1
            )
        }
        let microphone = PichiMeetingUICoordinators.microphoneTrack()
        var application = PichiMeetingUICoordinators.microphoneTrack()
        application.id = UUID()
        application.kind = .applicationAudio
        session.audioTracks = [microphone, application]
        session.transcriptSegments = parts.map { speaker, start, end in
            MeetingTranscriptSegment(
                id: UUID(),
                start: MeetingMediaTime(value: start * 1000, timescale: 1000),
                end: MeetingMediaTime(value: end * 1000, timescale: 1000),
                sourceTrackID: speaker == self.owner ? microphone.id : application.id,
                speakerID: speaker,
                text: "hello",
                revision: 0,
                status: .final,
                overlap: .none,
                completeness: .complete,
                isLikelyEcho: false
            )
        }
        return session
    }
}

final nonisolated class CallTileClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 0
    var now: TimeInterval { self.lock.withLock { self.value } }
    func set(_ value: TimeInterval) { self.lock.withLock { self.value = value } }
}
