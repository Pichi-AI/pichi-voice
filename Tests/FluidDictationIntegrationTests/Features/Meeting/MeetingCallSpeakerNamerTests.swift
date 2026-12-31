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
                let marked = variant != "noMarkers" && (variant != "tooShort" || second >= 13)
                var tiles = [local, remote, third]
                tiles[variant == "different" ? 2 : 1].isSpeaking = marked
                timeline.add(tiles, at: Double(100 + second))
            }
            let count = MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline)
            XCTAssertEqual(count, ["pair", "differentVoice"].contains(variant) ? 1 : 0, variant)
            XCTAssertEqual(session.speakers[1].displayName, variant == "pair" ? "Remote" : "Speaker 2", variant)
            if variant == "differentVoice" { XCTAssertEqual(session.speakers[2].displayName, "Remote") }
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
            let marked = variant == "short" ? 0...2 : (variant == "partly" ? 0...5 : 0...10)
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
            var session = self.session(variant == "secondVoice" ? [(self.first, 0, 10), (self.second, 10, 12)] : [(self.first, 0, 10)])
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

    func testDoesNotAssignSharedVoiceNameToMultipleSpeakersOrCountDuplicateWords() {
        var session = self.session([(self.first, 0, 5), (self.second, 5, 10)])
        XCTAssertEqual(self.apply(to: &session, [("One", 0, 5), ("ONE", 5, 10)], own: nil), 0)
        session = self.session([(self.first, 0, 2), (self.first, 0, 2)])
        XCTAssertEqual(self.apply(to: &session, [("One", 0, 2)], own: nil), 0)
        session = self.session([(self.first, 0, 10)])
        XCTAssertEqual(self.apply(to: &session, [("One", 0, 8), ("Two", 8, 10)], own: nil), 0)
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
        var config = MeetingCaptureConfiguration(mode: .onlineCall, title: "Test", applicationAudioScope: .systemAudio,
            microphone: .init(captureDeviceID: "fixture", displayName: "Mic"))
        XCTAssertFalse(MeetingCallSpeakerMonitor.enabled(for: config))
        reopened.applyCallObservation(to: &config)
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
        XCTAssertEqual(timeline.turns, [.init(name: "One", start: 1, end: 2), .init(name: "One", start: 8, end: 9)])
    }

    private func apply(to session: inout MeetingSession, _ turns: [(String, Double, Double)], own: String?, shared: String? = nil) -> Int {
        var timeline = MeetingCallSpeakerTimeline()
        if let own { timeline.add([.init(name: own, isOwn: true)], at: 100) }
        if let shared { timeline.add([.init(name: shared), .init(name: shared.lowercased())], at: 100) }
        for (name, start, end) in turns {
            for time in stride(from: start, through: end, by: 0.5) {
                timeline.add([.init(name: name, isSpeaking: true)], at: 100 + time)
            }
        }
        return MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline)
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
