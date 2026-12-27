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
        XCTAssertEqual(self.logs, [
            "call_names voices=2 named=2 turns=4 own=true you=false speakers=3 segments=4 unassigned=0",
            "call_voice v1 track=applicationAudio outcome=named spoken=8 marked=8 best=8",
            "call_voice v2 track=applicationAudio outcome=named spoken=5 marked=5 best=5",
        ])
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

    func testOtherPersonHeardByTheMicrophoneIsNamedButTheUserIsNot() {
        var session = self.session([(self.first, 5, 15), (self.second, 16, 26)])
        session.speakers[1].trackKind = .microphone
        session.speakers[2].trackKind = .microphone
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 5, 15), ("Имя А", 16, 26)], own: "Имя А"), 1)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Имя Б", "Speaker 3"])
        XCTAssertEqual(self.logs.last, "call_voice v2 track=microphone outcome=own_name spoken=10 marked=10 best=10")
    }

    func testVoiceOfTheUsersTileBecomesTheUser() {
        var session = self.session([(self.first, 5, 15), (self.second, 16, 26)])
        session.speakers[0].isLocalUser = false
        session.speakers[1].trackKind = .microphone
        session.speakers[2].trackKind = .microphone
        XCTAssertEqual(self.apply(to: &session, [("Имя А", 5, 15), ("Имя Б", 16, 26)], own: "Имя А"), 1)
        XCTAssertEqual(session.speakers.map(\.isLocalUser), [false, true, false])
        XCTAssertNotEqual(session.speakers[1].displayName, "Имя А")
        XCTAssertNotEqual(session.speakers[1].usesCustomDisplayName, true)
        XCTAssertEqual(session.speakers[2].displayName, "Имя Б")
    }

    func testDoubtfulVoiceIsNotTakenForTheUser() {
        let cases: [(String, MeetingAudioTrackKind, [(String, Double, Double)])] = [
            ("too short", .microphone, [("Имя А", 5, 7)]),
            ("shared with another person", .microphone, [("Имя А", 5, 10), ("Имя Б", 10, 15)]),
            ("sound of the call itself", .applicationAudio, [("Имя А", 5, 15)]),
        ]
        for (label, track, turns) in cases {
            var session = self.session([(self.first, 5, 15)])
            session.speakers[0].isLocalUser = false
            session.speakers[1].trackKind = track
            XCTAssertEqual(self.apply(to: &session, turns, own: "Имя А"), 0, label)
            XCTAssertFalse(session.speakers.contains(where: \.isLocalUser), label)
        }
    }

    func testAlreadyKnownUserIsNotReplaced() {
        var session = self.session([(self.owner, 0, 4), (self.first, 5, 15)])
        session.speakers[1].trackKind = .microphone
        XCTAssertEqual(self.apply(to: &session, [("Имя А", 5, 15)], own: "Имя А"), 0)
        XCTAssertEqual(session.speakers.map(\.isLocalUser), [true, false, false])
    }

    func testMicrophoneVoiceStaysUnnamedWhenTheUsersTileIsUnknown() {
        var session = self.session([(self.first, 5, 15), (self.second, 16, 26)])
        session.speakers[1].trackKind = .microphone
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 5, 15), ("Имя В", 16, 26)], own: nil), 1)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Speaker 2", "Имя В"])
    }

    func testUserIsTheMicrophoneVoiceNobodyElseSpokeWith() {
        var session = self.session([(self.first, 5, 15), (self.second, 16, 26)])
        session.speakers[0].isLocalUser = false
        session.speakers[1].trackKind = .microphone
        var timeline = MeetingCallSpeakerTimeline(startedAt: 100, dates: .always, showsUser: false)
        timeline.addTurn("Имя А", from: 105, to: 116)
        timeline.addTurn("Имя Б", from: 116, to: 127)
        XCTAssertEqual(self.apply(to: &session, timeline), 1)
        XCTAssertEqual(session.speakers.map(\.isLocalUser), [false, true, false])
        XCTAssertEqual(session.speakers[2].displayName, "Имя Б")
        XCTAssertNotEqual(session.speakers[1].displayName, "Имя А")
    }

    func testOtherPersonAlsoHeardByTheMicrophoneIsNotTheUser() {
        var session = self.session([(self.first, 5, 15), (self.second, 5, 15)])
        session.speakers[0].isLocalUser = false
        session.speakers[1].trackKind = .microphone
        var timeline = MeetingCallSpeakerTimeline(startedAt: 100, dates: .always, showsUser: false)
        timeline.addTurn("Имя Б", from: 105, to: 116)
        XCTAssertEqual(self.apply(to: &session, timeline), 1)
        XCTAssertFalse(session.speakers.contains(where: \.isLocalUser))

        var pair = self.session([(self.first, 5, 15), (self.second, 5, 15)])
        pair.speakers[0].isLocalUser = false
        pair.speakers[1].trackKind = .microphone
        XCTAssertEqual(self.apply(to: &pair, self.callOfTwo()), 1)
        XCTAssertFalse(pair.speakers.contains(where: \.isLocalUser))
    }

    func testCallOfTwoNamesTheOtherPersonAndTheUserWithoutAMarkedSpeaker() {
        var session = self.session([(self.first, 5, 15), (self.second, 16, 26)])
        session.speakers[0].isLocalUser = false
        session.speakers[1].trackKind = .microphone
        XCTAssertEqual(self.apply(to: &session, self.callOfTwo()), 1)
        XCTAssertEqual(session.speakers.map(\.isLocalUser), [false, true, false])
        XCTAssertEqual(session.speakers[2].displayName, "Имя Б")
        XCTAssertFalse(self.logs.joined().contains("Имя"))
    }

    func testSavedNameOfTheUserMarksTheirVoiceAndIsNotGivenToOthers() {
        var session = self.session([(self.first, 5, 15), (self.second, 16, 26)])
        session.speakers[0].isLocalUser = false
        session.speakers[1].trackKind = .microphone
        var timeline = MeetingCallSpeakerTimeline(startedAt: 100, dates: .always, showsUser: false)
        timeline.addTurn("Имя А", from: 105, to: 116)
        timeline.addTurn("Имя Б", from: 116, to: 127)
        XCTAssertEqual(self.apply(to: &session, timeline, userNames: ["имя  а"]), 1)
        XCTAssertEqual(session.speakers.map(\.isLocalUser), [false, true, false])
        XCTAssertEqual(session.speakers[2].displayName, "Имя Б")

        var other = self.session([(self.first, 5, 15)])
        other.speakers[0].isLocalUser = false
        other.speakers[1].trackKind = .microphone
        XCTAssertEqual(self.apply(to: &other, timeline, userNames: ["Имя Б"]), 1)
        XCTAssertEqual(other.speakers[1].displayName, "Имя А")
        XCTAssertFalse(other.speakers.contains(where: \.isLocalUser), "Somebody else was marked while this voice spoke")
    }

    func testNamesakeHeardFromTheCallIsNotTheUser() {
        for showsUser in [true, false] {
            var session = self.session([(self.first, 5, 15), (self.second, 16, 26)])
            session.speakers[0].isLocalUser = false
            session.speakers[1].trackKind = .microphone
            var timeline = MeetingCallSpeakerTimeline(startedAt: 100, dates: .always, showsUser: showsUser)
            timeline.addTurn("Имя А", from: 116, to: 127)
            XCTAssertEqual(self.apply(to: &session, timeline, userNames: ["Имя А"]), 1)
            XCTAssertEqual(session.speakers[2].displayName, "Имя А")
            XCTAssertFalse(session.speakers.contains(where: \.isLocalUser))
            XCTAssertTrue(self.logs.contains { $0.hasSuffix(" saved_name_rejected=true") })
            self.logs = []
        }
    }

    func testSavedNameIsKeptWhenTheMicrophoneSpeaksUnderItToo() {
        var session = self.session([(self.first, 5, 15), (self.second, 5, 15)])
        session.speakers[0].isLocalUser = false
        session.speakers[1].trackKind = .microphone
        var timeline = MeetingCallSpeakerTimeline(startedAt: 100, dates: .always)
        timeline.addTurn("Имя А", from: 105, to: 116)
        XCTAssertEqual(self.apply(to: &session, timeline, userNames: ["Имя А"]), 0)
        XCTAssertEqual(session.speakers.map(\.isLocalUser), [false, true, false])
        XCTAssertFalse(self.logs.contains { $0.contains("saved_name_rejected") })
    }

    func testSavedNameTellsTheOtherPersonWhenBothTilesLookAlike() {
        let tiles = [MeetingCallSpeakerTile(name: "Имя А"), MeetingCallSpeakerTile(name: "Имя Б")]
        var timeline = MeetingCallSpeakerTimeline(startedAt: 100, dates: .always, showsUser: false)
        for time in 101...130 { timeline.add(tiles, at: Double(time)) }
        for (names, expected) in [(["Имя А"], "Имя Б"), (["Имя Я"], "Speaker 3"), ([], "Speaker 3"), (["Имя А", "Имя Б"], "Speaker 3")] {
            var session = self.session([(self.first, 5, 15), (self.second, 16, 26)])
            session.speakers[0].isLocalUser = false
            session.speakers[1].trackKind = .microphone
            _ = self.apply(to: &session, timeline, userNames: names)
            XCTAssertEqual(session.speakers[2].displayName, expected, "\(names.count)")
            XCTAssertEqual(session.speakers[1].isLocalUser, expected == "Имя Б", "\(names.count)")
        }
    }

    func testCallFromBeforeARestartOfTheMacDoesNotNameThisRecording() {
        let today = Date()
        let yesterday = DateInterval(start: today.addingTimeInterval(-86_400), duration: 60)
        for (dates, expected) in [(yesterday, "Speaker 2"), (DateInterval(start: today, duration: 60), "Имя Б")] {
            var session = self.session([(self.first, 5, 15)])
            var timeline = MeetingCallSpeakerTimeline(startedAt: 100, dates: dates)
            timeline.addTurn("Имя Б", from: 105, to: 115)
            _ = self.apply(to: &session, timeline)
            XCTAssertEqual(session.speakers[1].displayName, expected)
        }
    }

    func testCallOfTwoDoesNotGiveOneNameToTwoVoices() {
        var several = self.session([(self.first, 5, 15), (self.second, 16, 26)])
        XCTAssertEqual(self.apply(to: &several, self.callOfTwo()), 0)
        XCTAssertEqual(several.speakers.map(\.displayName), ["Speaker 1", "Speaker 2", "Speaker 3"])

        var remark = self.session([(self.first, 5, 15), (self.second, 16, 18)])
        XCTAssertEqual(self.apply(to: &remark, self.callOfTwo()), 1)
        XCTAssertEqual(remark.speakers.map(\.displayName), ["Speaker 1", "Имя Б", "Speaker 3"])
    }

    func testTwoVoicesUnderOneMarkedTileBothGetItsName() {
        var session = self.session([(self.first, 5, 15), (self.second, 16, 26)])
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 5, 26)], own: "Имя А"), 2)
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Имя Б", "Имя Б"])
    }

    func testTwoTilesOfALargerCallNameNobody() {
        var session = self.session([(self.first, 5, 15)])
        var timeline = self.callOfTwo()
        timeline.add([.init(name: "Имя Б"), .init(name: "Имя В"), .init(name: "Имя А")], at: 131)
        XCTAssertEqual(self.apply(to: &session, timeline), 0)
        XCTAssertEqual(session.speakers[1].displayName, "Speaker 2")
    }

    func testTwoPeopleJoinedByAThirdAreAllRecognized() {
        for (label, own) in [("user speaks after the third joined", (Int64(21), Int64(29))), ("user speaks only before", (2, 10))] {
            var session = self.session([(self.owner, own.0, own.1), (self.first, 10, 20), (self.first, 30, 35), (self.second, 36, 46)])
            session.speakers[0].isLocalUser = false
            var timeline = MeetingCallSpeakerTimeline(startedAt: 100, dates: .always, showsUser: false)
            for time in 101...120 {
                timeline.add([.init(name: "Имя Б", isOnlyOther: true), .init(name: "Имя А", isOwn: true)], at: Double(time))
            }
            for time in 121...150 {
                let speaker = time < 130 ? "Имя А" : time < 136 ? "Имя Б" : "Имя В"
                timeline.add(["Имя А", "Имя Б", "Имя В"].map { .init(name: $0, isSpeaking: $0 == speaker) }, at: Double(time))
            }
            XCTAssertEqual(self.apply(to: &session, timeline), 2, label)
            XCTAssertEqual(session.speakers.map(\.isLocalUser), [true, false, false], label)
            XCTAssertEqual(session.speakers.dropFirst().map(\.displayName), ["Имя Б", "Имя В"], label)
            XCTAssertEqual(self.logs.filter { $0.contains(" own=true you=true ") }.count, 1, label)
            self.logs = []
        }
    }

    func testOwnNameSeenOnlyInAPairIsDroppedWhenTheCallSpeaksUnderIt() {
        var session = self.session([(self.first, 5, 15)])
        var timeline = MeetingCallSpeakerTimeline(startedAt: 100, dates: .always, showsUser: false)
        timeline.add([.init(name: "Имя Б", isOnlyOther: true), .init(name: "Имя А", isOwn: true)], at: 101)
        for time in 102...130 { timeline.add([.init(name: "Имя А", isSpeaking: true), .init(name: "Имя Б")], at: Double(time)) }
        XCTAssertEqual(self.apply(to: &session, timeline), 1)
        XCTAssertEqual(session.speakers[1].displayName, "Имя А")
    }

    func testPairsThatDisagreeAboutTheUserAreNotUsed() {
        var session = self.session([(self.first, 5, 15)])
        var timeline = MeetingCallSpeakerTimeline(startedAt: 100, dates: .always, showsUser: false)
        for time in 101...130 {
            let isLate = time > 120
            timeline.add([
                .init(name: "Имя А", isOwn: !isLate, isOnlyOther: isLate),
                .init(name: "Имя Б", isOwn: isLate, isOnlyOther: !isLate),
            ], at: Double(time))
        }
        XCTAssertEqual(self.apply(to: &session, timeline), 0)
        XCTAssertEqual(session.speakers[1].displayName, "Speaker 2")
        XCTAssertTrue(self.logs[0].contains(" own=false "))
    }

    func testUserIsMarkedOnlyWhenOneMicrophoneVoiceStandsOut() {
        for own in ["Имя А", nil] {
            for (end, expected) in [(Int64(20), false), (15, true)] {
                var session = self.session([(self.first, 0, 10), (self.second, 11, end)])
                session.speakers[0].isLocalUser = false
                session.speakers[1].trackKind = .microphone
                session.speakers[2].trackKind = .microphone
                var timeline = MeetingCallSpeakerTimeline(startedAt: 100, dates: .always, ownNames: own.map { [$0] } ?? [], showsUser: false)
                timeline.addTurn("Имя А", from: 100, to: 121)
                XCTAssertEqual(self.apply(to: &session, timeline), 0)
                XCTAssertEqual(session.speakers.map(\.isLocalUser), [false, expected, false], "\(own != nil) \(end)")
            }
        }
    }

    func testNameSpokenByAMergedVoiceOfTheCallIsNotTheUsers() {
        for (overlap, expected) in [(Int64(10), false), (4, true)] {
            var session = self.session([(self.first, 5, 25), (self.second, 5, 5 + overlap), (self.second, 26, 46)])
            if !expected { session.transcriptSegments[0].end = MeetingMediaTime(value: 15_000, timescale: 1000) }
            session.speakers[0].isLocalUser = false
            session.speakers[1].trackKind = .microphone
            var timeline = MeetingCallSpeakerTimeline(startedAt: 100, dates: .always, showsUser: false)
            timeline.addTurn("Имя А", from: 105, to: 125)
            timeline.addTurn("Имя Б", from: 126, to: 136)
            timeline.addTurn("Имя В", from: 136, to: 146)
            _ = self.apply(to: &session, timeline)
            XCTAssertTrue(self.logs.contains { $0.hasPrefix("call_voice v2 track=applicationAudio outcome=several_people") })
            XCTAssertEqual(session.speakers[1].isLocalUser, expected, "\(overlap)")
            self.logs = []
        }
    }

    func testShortMarksInsideALongPairDoNotHideIt() {
        var session = self.session([(self.first, 5, 9), (self.second, 16, 26)])
        session.speakers[0].isLocalUser = false
        session.speakers[1].trackKind = .microphone
        var timeline = MeetingCallSpeakerTimeline(startedAt: 100, dates: .always, showsUser: false)
        for time in 101...130 {
            timeline.add([.init(name: "Имя А"), .init(name: "Имя Б", isSpeaking: time == 111 || time == 114)], at: Double(time))
        }
        XCTAssertEqual(self.apply(to: &session, timeline, userNames: ["Имя А"]), 1)
        XCTAssertEqual(session.speakers[2].displayName, "Имя Б")
        XCTAssertEqual(self.logs.last, "call_voice v2 track=applicationAudio outcome=named spoken=10 marked=10 best=10")
    }

    func testTwoSecondsOfSpeechAreNotEnoughForAName() {
        for (end, expected) in [(Int64(7), "Speaker 2"), (8, "Имя Б")] {
            var session = self.session([(self.first, 5, end)])
            _ = self.apply(to: &session, [("Имя Б", 5, Double(end))], own: "Имя А")
            XCTAssertEqual(session.speakers[1].displayName, expected)
        }
    }

    func testUserWhoSpokeMostlyBeforeTheThirdJoinedIsRecognized() {
        let cases: [(String, Int64, Int64, [(String, Double, Double)])] = [
            ("a minute and a half under their tile", 600, 90, [("Имя А", 640, 730)]),
            ("neither part is enough alone", 30, 60, [("Имя А", 640, 670)]),
            ("a second under their tile", 600, 1, [("Имя А", 640, 641)]),
            ("a moment under another tile", 600, 2, [("Имя Б", 640.2, 640.8)]),
        ]
        for (label, before, after, turns) in cases {
            var session = self.session([
                (self.owner, 0, before), (self.first, 600, 640), (self.owner, 640, 640 + after),
                (self.first, 740, 750), (self.second, 751, 761),
            ])
            session.speakers[0].isLocalUser = false
            let timeline = self.pairJoinedByAThird(at: 640, turns + [("Имя Б", 740, 750), ("Имя В", 751, 761)])
            XCTAssertEqual(self.apply(to: &session, timeline), 2, label)
            XCTAssertEqual(session.speakers.map(\.isLocalUser), [true, false, false], label)
            XCTAssertEqual(session.speakers.dropFirst().map(\.displayName), ["Имя Б", "Имя В"], label)
        }
    }

    func testEchoOfTheOtherPersonBeforeTheThirdJoinedIsNotTheUser() {
        let cases: [(String, Int64, Int64, Double)] = [
            ("long echo", 600, 730, 730),
            ("echo shorter than the later speech", 50, 715, 675),
        ]
        for (label, echoEnd, end, markEnd) in cases {
            var session = self.session([(self.owner, 0, echoEnd), (self.first, 0, echoEnd), (self.owner, 640, end)])
            session.speakers[0].isLocalUser = false
            _ = self.apply(to: &session, self.pairJoinedByAThird(at: 640, [("Имя А", 640, markEnd)]))
            XCTAssertFalse(session.speakers.contains(where: \.isLocalUser), label)
        }
    }

    func testVoiceUnderAnotherTileAfterTheThirdJoinedIsNotTheUser() {
        for turns in [[("Имя Б", 640.0, 650.0)], [("Имя А", 640.0, 645.0), ("Имя В", 645.0, 650.0)]] {
            var session = self.session([(self.owner, 0, 600), (self.first, 600, 640), (self.owner, 640, 650)])
            session.speakers[0].isLocalUser = false
            _ = self.apply(to: &session, self.pairJoinedByAThird(at: 640, turns))
            XCTAssertFalse(session.speakers.contains(where: \.isLocalUser), "\(turns.count)")
        }
    }

    func testVoiceMostlyHeardWithoutAPairOrATileIsNotTheUser() {
        for turns in [[], [("Имя А", 0.0, 20.0)]] {
            var session = self.session([(self.owner, 0, 20), (self.owner, 640, 700)])
            session.speakers[0].isLocalUser = false
            _ = self.apply(to: &session, self.pairJoinedByAThird(at: 640, turns))
            XCTAssertFalse(session.speakers.contains(where: \.isLocalUser), "\(turns.count)")
        }
    }

    func testRecognizedUserKeepsAShortRemarkUnderAnotherTile() {
        var session = self.session([(self.owner, 0, 600), (self.owner, 640, 645), (self.owner, 645, 648)])
        session.speakers[0].isLocalUser = false
        let timeline = self.pairJoinedByAThird(at: 640, [("Имя А", 640, 645), ("Имя Б", 645, 647.5)])
        XCTAssertEqual(self.apply(to: &session, timeline), 0)
        XCTAssertEqual(session.speakers.map(\.isLocalUser), [true, false, false])
        XCTAssertEqual(session.transcriptSegments.map(\.speakerID), [self.owner, self.owner, self.owner])
    }

    func testCallSpeechWithoutAVoiceStillRevealsAnEcho() {
        for (remoteEnd, expected) in [(Int64(15), false), (9, true)] {
            var session = self.session([(self.owner, 5, 15), (self.first, 5, remoteEnd), (self.first, 5, remoteEnd)])
            session.speakers[0].isLocalUser = false
            self.placeOnTracks(&session) { _ in .applicationAudio }
            session.transcriptSegments[0].sourceTrackID = session.audioTracks[0].id
            session.transcriptSegments[1].speakerID = nil
            session.transcriptSegments[2].speakerID = expected ? self.first : nil
            _ = self.apply(to: &session, self.callOfTwo())
            XCTAssertEqual(session.speakers[0].isLocalUser, expected, "\(remoteEnd)")
        }
    }

    func testShortSecondVoiceDoesNotHideTheOtherPersonOfACallOfTwo() {
        for (end, expected) in [(Int64(1806), ["Имя Б", "Speaker 3"]), (2010, ["Speaker 2", "Speaker 3"])] {
            var session = self.session([(self.first, 0, 1800), (self.second, 1801, end)])
            _ = self.apply(to: &session, self.pair(until: 2010))
            XCTAssertEqual(session.speakers.dropFirst().map(\.displayName), expected, "\(end)")
        }
    }

    func testCallAfterTheMacSleptDuringTheRecordingStillNamesIt() {
        for (hasEnd, expected) in [(true, "Имя Б"), (false, "Speaker 2")] {
            var session = self.session([(self.first, 35, 45)])
            session.timebase.recordingTimePolicy = .hostMonotonicV1
            session.timebase.endedHostTime = 160_000_000_000
            session.endedAt = hasEnd ? session.startedAt.addingTimeInterval(3660) : nil
            let dates = DateInterval(start: session.startedAt.addingTimeInterval(3630), duration: 30)
            var timeline = MeetingCallSpeakerTimeline(startedAt: 130, dates: dates)
            timeline.addTurn("Имя Б", from: 135, to: 145)
            _ = self.apply(to: &session, timeline)
            XCTAssertEqual(session.speakers[1].displayName, expected)
        }
    }

    private func pair(until end: Int) -> MeetingCallSpeakerTimeline {
        var timeline = MeetingCallSpeakerTimeline(startedAt: 100, dates: .always, showsUser: false)
        for time in 1...end {
            timeline.add([.init(name: "Имя Б", isOnlyOther: true), .init(name: "Имя А", isOwn: true)], at: 100 + Double(time))
        }
        return timeline
    }

    private func pairJoinedByAThird(at time: Int, _ turns: [(String, Double, Double)]) -> MeetingCallSpeakerTimeline {
        var timeline = self.pair(until: time)
        timeline.add(["Имя А", "Имя Б", "Имя В"].map { .init(name: $0) }, at: 100 + Double(time))
        for (name, start, end) in turns { timeline.addTurn(name, from: 100 + start, to: 100 + end) }
        return timeline
    }

    private func callOfTwo() -> MeetingCallSpeakerTimeline {
        var timeline = MeetingCallSpeakerTimeline(startedAt: 100, dates: .always, showsUser: false)
        let tiles = [MeetingCallSpeakerTile(name: "Имя Б", isOnlyOther: true), MeetingCallSpeakerTile(isOwn: true)]
        for time in 101...130 { timeline.add(tiles, at: Double(time)) }
        return timeline
    }

    private func apply(to session: inout MeetingSession, _ timeline: MeetingCallSpeakerTimeline, userNames: [String] = []) -> Int {
        let store = MeetingCallSpeakerTimelineStore()
        store.add(timeline)
        return MeetingCallSpeakerNamer.applyTimeline(to: &session, timelines: store, userNames: userNames) { self.logs.append($0) }
    }

    func testVoiceSharedByPeopleIsSplitByTheirTiles() {
        var session = self.session(self.words(self.first, 5..<10) + self.words(self.first, 11..<16)
            + self.words(self.first, 17..<18) + self.words(self.first, 20..<23))
        let turns = [("Имя Б", 6.0, 11.0), ("Имя В", 12.0, 16.5), ("Имя Б", 17.0, 19.0), ("Имя А", 20.0, 23.0)]
        XCTAssertEqual(self.apply(to: &session, turns, own: "Имя А"), 2)
        XCTAssertEqual(
            self.spokenNames(session),
            Array(repeating: "Имя Б", count: 5) + Array(repeating: "Имя В", count: 5) + ["Имя Б"] + Array(repeating: "Speaker 1", count: 3)
        )
        XCTAssertEqual(session.speakers.map(\.displayName), ["Speaker 1", "Speaker 2", "Speaker 3", "Имя Б", "Имя В"])
        XCTAssertEqual(self.logs.last, "call_split v1 people=2 moved=14 kept=0")
        XCTAssertFalse(self.logs.contains { $0.contains("Имя") })
    }

    func testWordsFromTheCallUnderAnotherTileAreNotTheUsers() {
        var session = self.session(self.words(self.owner, 5..<10) + self.words(self.owner, 11..<16) + self.words(self.owner, 17..<21))
        self.placeOnTracks(&session) { (5..<10).contains($0) ? .microphone : .applicationAudio }
        let turns = [("Имя А", 5.0, 10.0), ("Имя Б", 11.0, 16.0), ("Имя В", 17.0, 21.0)]
        XCTAssertEqual(self.apply(to: &session, turns, own: "Имя А"), 2)
        XCTAssertEqual(
            self.spokenNames(session),
            Array(repeating: "Speaker 1", count: 5) + Array(repeating: "Имя Б", count: 5) + Array(repeating: "Имя В", count: 4)
        )
        XCTAssertEqual(session.speakers.filter(\.isLocalUser).map(\.id), [self.owner])
        XCTAssertEqual(session.speakers.suffix(2).map(\.trackKind), [.applicationAudio, .applicationAudio])
        XCTAssertEqual(self.logs.last, "call_split you people=2 moved=9 kept=0")
    }

    func testUserKeepsTheirWordsFromTheMicrophoneAndUnderTheirOwnTile() {
        let cases: [(String, MeetingAudioTrackKind, String, String?)] = [
            ("microphone under another tile", .microphone, "Имя Б", "Имя А"),
            ("call audio under their own tile", .applicationAudio, "Имя А", "Имя А"),
            ("nobody knows which tile is theirs", .applicationAudio, "Имя Б", nil),
        ]
        for (label, kind, name, own) in cases {
            var session = self.session(self.words(self.owner, 5..<15))
            self.placeOnTracks(&session) { _ in kind }
            XCTAssertEqual(self.apply(to: &session, [(name, 5, 15)], own: own), 0, label)
            XCTAssertEqual(self.spokenNames(session), Array(repeating: "Speaker 1", count: 10), label)
        }
    }

    func testMostlyOnePersonsVoiceStillGivesTheOtherPersonTheirWords() {
        var session = self.session(self.words(self.first, 5..<17) + self.words(self.first, 18..<22))
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 5, 17), ("Имя В", 18, 22)], own: "Имя А"), 2)
        XCTAssertEqual(self.spokenNames(session), Array(repeating: "Имя Б", count: 12) + Array(repeating: "Имя В", count: 4))
        XCTAssertEqual(session.speakers[1].displayName, "Имя Б")
    }

    func testPeopleTalkingWithoutAPauseAreSplitByWord() {
        var session = self.session(self.words(self.first, 5..<15))
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 5, 9.5), ("Имя В", 11, 15)], own: "Имя А"), 2)
        XCTAssertEqual(self.spokenNames(session), Array(repeating: "Имя Б", count: 5) + Array(repeating: "Имя В", count: 5))
    }

    func testPhraseBeforeAPauseDoesNotGetTheNameMarkedAfterIt() {
        for next in [Int64(13), 14] {
            for resumedAt in [nil, 113.2] {
                var timeline = self.timeline([("Имя Б", 5, 10)], own: "Имя А")
                timeline.add([], at: 113.3, resumedAt: resumedAt)
                for time in 114...118 {
                    timeline.add([MeetingCallSpeakerTile(name: "Имя В", isSpeaking: true)], at: Double(time))
                }
                XCTAssertEqual(timeline.turns.last, .init(name: "Имя В", start: 113.3, end: 118))
                var session = self.session(self.words(self.first, 5..<10) + self.words(self.first, 11..<13) + self.words(self.first, next..<18))
                XCTAssertEqual(self.apply(to: &session, timeline), 2)
                XCTAssertEqual(
                    self.spokenNames(session),
                    Array(repeating: "Имя Б", count: 5)
                        + Array(repeating: resumedAt == nil ? "Имя В" : "Speaker 2", count: 2)
                        + Array(repeating: "Имя В", count: Int(18 - next)),
                    "next=\(next) resumed=\(resumedAt != nil)"
                )
            }
        }
    }

    func testSplitKeepsManualChoicesAndUnmarkedSpeech() {
        var session = self.session(self.words(self.first, 5..<10) + self.words(self.first, 11..<16) + self.words(self.first, 30..<32))
        session.transcriptSegments[0].isUserSpeakerAssigned = true
        XCTAssertEqual(self.apply(to: &session, [("Имя Б", 5, 10), ("Имя В", 11, 16)], own: "Имя А"), 2)
        XCTAssertEqual(
            self.spokenNames(session),
            ["Speaker 2"] + Array(repeating: "Имя Б", count: 4) + Array(repeating: "Имя В", count: 5) + ["Speaker 2", "Speaker 2"]
        )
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

    private func words(_ speaker: UUID, _ seconds: Range<Int64>) -> [(UUID, Int64, Int64)] {
        seconds.map { (speaker, $0, $0 + 1) }
    }

    private func placeOnTracks(_ session: inout MeetingSession, _ kind: (Int) -> MeetingAudioTrackKind) {
        let microphone = PichiMeetingUICoordinators.microphoneTrack()
        var application = PichiMeetingUICoordinators.microphoneTrack()
        application.kind = .applicationAudio
        session.audioTracks = [microphone, application]
        for index in session.transcriptSegments.indices {
            let second = Int(session.transcriptSegments[index].start.seconds)
            session.transcriptSegments[index].sourceTrackID = kind(second) == .microphone ? microphone.id : application.id
        }
    }

    private func spokenNames(_ session: MeetingSession) -> [String?] {
        session.transcriptSegments.map { segment in
            session.speakers.first { $0.id == segment.speakerID }?.displayName
        }
    }

    private func apply(
        to session: inout MeetingSession,
        _ turns: [(String, Double, Double)],
        own: String?,
        shared: String? = nil
    ) -> Int {
        let store = MeetingCallSpeakerTimelineStore()
        store.add(self.timeline(turns, own: own, shared: shared))
        return MeetingCallSpeakerNamer.applyTimeline(to: &session, timelines: store) { self.logs.append($0) }
    }

    private func timeline(
        _ turns: [(String, Double, Double)],
        own: String?,
        shared: String? = nil,
        offset: Double = 100
    ) -> MeetingCallSpeakerTimeline {
        var timeline = MeetingCallSpeakerTimeline(startedAt: offset, dates: .always)
        if let own { timeline.add([MeetingCallSpeakerTile(name: own, isOwn: true)], at: offset) }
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

nonisolated extension DateInterval {
    static let always = DateInterval(start: .distantPast, end: .distantFuture)
}
