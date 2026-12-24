@testable import FluidVoice_Debug
import XCTest

@MainActor
final class MeetingCallSpeakerNamerTests: XCTestCase {
    private let owner = UUID()
    private let first = UUID()
    private let second = UUID()
    private var logs: [String] = []

    func testEachVoiceGetsTheNameItSpokeWith() {
        var session = self.session([(self.owner, 0, 4), (self.first, 5, 10), (self.second, 11, 16), (self.first, 17, 20)])
        let named = self.apply(to: &session, [("Имя А", 0, 5), ("Имя Б", 5, 11), ("Имя В", 11, 17), ("Имя Б", 17, 21)], own: "Имя А")
        XCTAssertEqual(named, 2)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Имя Б", "Имя В"])
        XCTAssertEqual(session.speakers[1].identityCandidates.first?.source, MeetingCallSpeakerNamer.source)
        XCTAssertEqual(session.speakers[1].usesCustomDisplayName, true)
        XCTAssertEqual(self.logs, ["call_names voices=2 named=2 turns=4 own=true"])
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

    func testTypedCalendarAndOwnerNamesAreKept() {
        var session = self.session([(self.first, 5, 15), (self.second, 16, 26)])
        session.speakers[1].displayName = "Typed"
        session.speakers[1].usesCustomDisplayName = true
        session.speakers[2].displayName = "Invitee"
        session.speakers[2].identityCandidates = [MeetingIdentityCandidate(
            id: UUID(),
            displayName: "Invitee",
            source: MeetingCalendarSpeakerNamer.oneOnOneSource,
            rejected: false,
            confirmedAt: nil
        )]
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 5, 15), ("Имя В", 16, 26)], own: "Имя А"), 0)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Typed", "Invitee"])
    }

    func testAnotherCallDoesNotNameThisRecording() {
        var session = self.session([(self.first, 5, 15)])
        let store = MeetingCallSpeakerTimelineStore()
        store.add(self.timeline([("Имя Б", 5, 15)], own: "Имя А", offset: 5000))
        let named = MeetingCallSpeakerNamer.applyTimeline(to: &session, timelines: store) { self.logs.append($0) }
        XCTAssertEqual(named, 0)
        XCTAssertEqual(session.speakers[1].displayName, "Speaker 2")
        XCTAssertEqual(self.logs, [])
    }

    private func apply(
        to session: inout MeetingSession,
        _ turns: [(String, Double, Double)],
        own: String,
        shared: String? = nil
    ) -> Int {
        let store = MeetingCallSpeakerTimelineStore()
        store.add(self.timeline(turns, own: own, shared: shared))
        return MeetingCallSpeakerNamer.applyTimeline(to: &session, timelines: store) { self.logs.append($0) }
    }

    private func timeline(
        _ turns: [(String, Double, Double)],
        own: String,
        shared: String? = nil,
        offset: Double = 100
    ) -> MeetingCallSpeakerTimeline {
        var timeline = MeetingCallSpeakerTimeline(startedAt: offset)
        timeline.add([MeetingCallSpeakerTile(name: own, isOwn: true)], at: offset)
        if let shared { timeline.add([MeetingCallSpeakerTile(name: shared), MeetingCallSpeakerTile(name: shared)], at: offset) }
        for (name, start, end) in turns {
            timeline.add([], at: offset + start)
            for time in stride(from: start + 0.5, through: end, by: 0.5) {
                timeline.add([MeetingCallSpeakerTile(name: name, isSpeaking: true)], at: offset + time)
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
                identityCandidates: []
            )
        }
        session.transcriptSegments = parts.map { speaker, start, end in
            MeetingTranscriptSegment(
                id: UUID(),
                start: MeetingMediaTime(value: start * 1000, timescale: 1000),
                end: MeetingMediaTime(value: end * 1000, timescale: 1000),
                sourceTrackID: UUID(),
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
