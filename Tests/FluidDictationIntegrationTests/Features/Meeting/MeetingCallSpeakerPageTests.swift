import ApplicationServices
@testable import FluidVoice_Debug
import PichiCallObservation
import XCTest

final class MeetingCallSpeakerPageTests: XCTestCase {
    private let queue = DispatchQueue(label: "meeting.call.speakers.tests")
    private let timelines = MeetingCallSpeakerTimelineStore()
    private let pause = MeetingCallReadingPause()

    func testTelemostTilesGiveNamesTheSpeakerAndTheUser() throws {
        let reading = try self.read(self.page([
            self.tile("Имя А", own: true),
            self.tile("Имя Б", speaking: true),
            self.tile("Имя В"),
        ]))
        XCTAssertEqual(reading.status, .complete)
        XCTAssertEqual(reading.tiles, [
            MeetingCallSpeakerTile(name: "Имя А", isOwn: true),
            MeetingCallSpeakerTile(name: "Имя Б", isSpeaking: true),
            MeetingCallSpeakerTile(name: "Имя В"),
        ])
    }

    func testMarkerAroundTheNameIsReadTheSameWay() throws {
        let wrapped = PageNode("AXGroup", ["root_a", "rootTeleMessenger_b", "rootStroke_c"], children: [self.name("Имя Б")])
        let reading = try self.read(self.page([wrapped, self.tile("Имя А")]))
        XCTAssertEqual(reading.tiles, [
            MeetingCallSpeakerTile(name: "Имя Б", isSpeaking: true),
            MeetingCallSpeakerTile(name: "Имя А"),
        ])
    }

    func testMicrophoneButtonFindsTheUserWhenTheTileClassIsHidden() throws {
        let button = PageNode("AXButton", label: "Выключить микрофон")
        let own = try self.read(self.page([self.tile("Имя А", extra: [button]), self.tile("Имя Б")]))
        XCTAssertEqual(own.tiles.map(\.isOwn), [true, false])
        let organizer = try self.read(self.page([self.tile("Имя А", extra: [button]), self.tile("Имя Б", extra: [button])]))
        XCTAssertEqual(organizer.tiles.map(\.isOwn), [false, false])
    }

    func testUnclearNameIsLeftOutAndOtherPageTextIsNotRead() throws {
        let texts = [PageNode("AXStaticText", value: "ИА"), PageNode("AXStaticText", value: "Имя А")]
        let unclear = PageNode("AXGroup", children: [PageNode("AXGroup", ["rootTeleMessenger_b"]), PageNode("AXGroup", children: texts)])
        let chat = PageNode("AXGroup", children: [PageNode("AXStaticText", value: "Сообщение")])
        var reader = PageReader()
        var page = MeetingCallSpeakerPage<PageReader>(profile: TelemostCommunicationModule.speakerPage)
        let reading = page.read(root: self.page([unclear, self.tile("Имя Б")], extra: [chat]), reader: &reader)
        XCTAssertEqual(reading.tiles.map(\.name), [nil, "Имя Б"])
        XCTAssertFalse(reader.valuesRead.contains("Сообщение"))
    }

    func testAvatarInitialsInsideTheMarkerAreNotTheName() throws {
        let tile = PageNode("AXGroup", ["item_x"], children: [
            PageNode("AXGroup", ["rootTeleMessenger_x"], children: [PageNode("AXStaticText", value: "ИА")]),
            self.name("Имя А"),
        ])
        XCTAssertEqual(try self.read(self.page([tile, self.tile("Имя Б")])).tiles.map(\.name), ["Имя А", "Имя Б"])
    }

    func testOnlyTextOfATileIsItsNameWhenTheNameClassIsHidden() throws {
        let tiles = ["Имя А", "Имя Б"].map { value in
            PageNode("AXGroup", children: [
                PageNode("AXGroup", ["rootTeleMessenger_x"]),
                PageNode("AXGroup", children: [PageNode("AXStaticText", value: value)]),
            ])
        }
        XCTAssertEqual(try self.read(self.page(tiles)).tiles.map(\.name), ["Имя А", "Имя Б"])
        let toolbar = PageNode("AXStaticText", value: "Участники")
        let single = PageNode("AXGroup", ["rootTeleMessenger_x"])
        XCTAssertEqual(try self.read(self.page([single], extra: [toolbar])).tiles.map(\.name), [nil])
    }

    func testInterruptedReadGivesNoPeople() throws {
        let reading = try self.read(self.page([self.tile("Имя А", speaking: true)]), visits: 4)
        XCTAssertEqual(reading.status, .partial)
        XCTAssertEqual(reading.tiles, [])
        XCTAssertEqual(reading.nodes, 4)
    }

    func testMeetTilesGiveNamesAndTheSpeaker() throws {
        let tiles = [self.meetTile("Имя А"), self.meetTile("Имя Б", speaking: true), self.meetTile("Имя В")]
        let reading = try self.readMeet(tiles)
        XCTAssertEqual(reading.tiles, [
            MeetingCallSpeakerTile(name: "Имя А"),
            MeetingCallSpeakerTile(name: "Имя Б", isSpeaking: true),
            MeetingCallSpeakerTile(name: "Имя В"),
        ])
        XCTAssertFalse(reading.showsUser)
    }

    func testMeetCallOfTwoTellsTheOtherPersonFromTheUsersOwnTile() throws {
        let reading = try self.readMeet([self.meetTile("Имя А"), self.meetTile("Имя Б", speaking: true, floating: true)])
        XCTAssertEqual(reading.tiles, [
            MeetingCallSpeakerTile(name: "Имя А", isOnlyOther: true),
            MeetingCallSpeakerTile(name: "Имя Б", isOwn: true),
        ])
        let alike = try self.readMeet([self.meetTile("Имя А"), self.meetTile("Имя Б")])
        XCTAssertFalse(alike.tiles.contains { $0.isOwn || $0.isOnlyOther })
    }

    func testTimelineKeepsTimeWithTheOnlyOtherPerson() {
        var timeline = MeetingCallSpeakerTimeline(startedAt: 10, dates: .always, showsUser: false)
        let pair = [MeetingCallSpeakerTile(name: "Имя А", isOnlyOther: true), MeetingCallSpeakerTile(name: "Имя Б", isOwn: true)]
        timeline.add(pair, at: 11)
        timeline.add(pair, at: 12)
        timeline.add([MeetingCallSpeakerTile(name: "Имя В", isSpeaking: true), MeetingCallSpeakerTile(name: "Имя А")], at: 13)
        timeline.add(pair, at: 20)
        XCTAssertEqual(timeline.pairTurns, [.init(name: "Имя А", start: 10, end: 12)])
        XCTAssertEqual(timeline.turns, [.init(name: "Имя В", start: 12, end: 13)])
        XCTAssertEqual(timeline.forCallAudio(without: "Имя В").turns, [.init(name: "Имя А", start: 10, end: 12)])
    }

    func testTimelineKeepsOnlyMomentsWithOneSpeaker() {
        var timeline = MeetingCallSpeakerTimeline(startedAt: 10, dates: .always)
        let first = MeetingCallSpeakerTile(name: "Имя А", isSpeaking: true)
        let second = MeetingCallSpeakerTile(name: "Имя Б", isSpeaking: true)
        let silent = MeetingCallSpeakerTile(name: "Имя Б", isOwn: true)
        timeline.add([first, silent], at: 10.5)
        timeline.add([first, silent], at: 11)
        timeline.add([first, second], at: 11.5)
        timeline.add([MeetingCallSpeakerTile(isSpeaking: true)], at: 12)
        timeline.add([second], at: 12.5)
        timeline.add([second], at: 20)
        XCTAssertEqual(timeline.turns, [
            .init(name: "Имя А", start: 10, end: 11),
            .init(name: "Имя Б", start: 12, end: 12.5),
        ])
        XCTAssertEqual(timeline.ownNames, ["Имя Б"])
        timeline.add([first, first], at: 20.5)
        XCTAssertEqual(timeline.sharedNames, ["Имя А"])
    }

    func testLongPairIsNotCutByMarksInsideIt() {
        var timeline = MeetingCallSpeakerTimeline(startedAt: 10, dates: .always)
        timeline.addTurn("Имя А", from: 10, to: 14)
        timeline.add([.init(name: "Имя А")], at: 14)
        for time in [15.0, 16, 17] { timeline.add([.init(name: "Имя Б", isOnlyOther: true)], at: time) }
        timeline.addTurn("Имя А", from: 13, to: 20)
        XCTAssertEqual(timeline.forCallAudio().turns, [
            .init(name: "Имя А", start: 10, end: 14),
            .init(name: "Имя А", start: 13, end: 14),
            .init(name: "Имя Б", start: 14, end: 17),
            .init(name: "Имя А", start: 17, end: 20),
        ])
        XCTAssertEqual(timeline.forCallAudio(usesPairs: false).turns, timeline.turns)
    }

    func testTimelinesOfOneRecordingAreJoined() throws {
        let start = Date(timeIntervalSince1970: 1000)
        var first = MeetingCallSpeakerTimeline(startedAt: 10, dates: DateInterval(start: start, duration: 5))
        first.add([.init(name: "Имя А", isOwn: true), .init(name: "Имя Б", isSpeaking: true)], at: 11)
        first.add([.init(name: "Имя Г"), .init(name: "Имя Г")], at: 12)
        var second = MeetingCallSpeakerTimeline(
            startedAt: 20,
            dates: DateInterval(start: start.addingTimeInterval(10), duration: 5),
            coversOnlyCallAudio: true,
            showsUser: false
        )
        second.add([.init(name: "Имя В", isOnlyOther: true), .init(name: "Имя А", isOwn: true)], at: 21)
        second.add([.init(name: "Имя В", isSpeaking: true), .init(name: "Имя Б")], at: 22)
        self.timelines.add(second)
        self.timelines.add(first)

        let joined = try XCTUnwrap(self.timelines.timeline(from: 0, to: 100, during: .always))
        XCTAssertEqual(joined.startedAt, 10)
        XCTAssertEqual(joined.endedAt, 22)
        XCTAssertEqual(joined.dates, DateInterval(start: start, duration: 15))
        XCTAssertEqual(joined.turns, [.init(name: "Имя Б", start: 10, end: 11), .init(name: "Имя В", start: 21, end: 22)])
        XCTAssertEqual(joined.pairTurns, [.init(name: "Имя В", start: 20, end: 21)])
        XCTAssertEqual(joined.undecidedPairs, [.init(names: ["Имя Б", "Имя В"], start: 21, end: 22)])
        XCTAssertEqual(joined.names, ["Имя А", "Имя Б", "Имя В", "Имя Г"])
        XCTAssertEqual(joined.ownNames, ["Имя А"])
        XCTAssertEqual(joined.pairOwnNames, ["Имя А"])
        XCTAssertEqual(joined.sharedNames, ["Имя Г"])
        XCTAssertTrue(joined.coversOnlyCallAudio)
        XCTAssertFalse(joined.showsUser)
        XCTAssertEqual(self.timelines.timeline(from: 15, to: 100, during: .always)?.startedAt, 20)
    }

    func testRecordingOfABrowserCallReadsItsPage() throws {
        let observer = MeetingCommunicationModuleHost.makeMicrophoneDriver(
            application: self.target.application,
            onStatus: { _ in },
            handler: { _ in }
        )
        XCTAssertTrue(observer is MeetingModuleMicrophoneObserver)
        XCTAssertTrue(Mirror(reflecting: observer).descendant("speakers") as Any? is MeetingCallSpeakerMonitor)
        let modules = MeetingCommunicationModuleHost.snapshot
        XCTAssertEqual(modules.registration(id: "google-meet")?.speakerPage, GoogleMeetCommunicationModule.speakerPage)
        XCTAssertEqual(modules.registration(id: "yandex-telemost")?.speakerPage, TelemostCommunicationModule.speakerPage)
    }

    func testMonitorHandsOverTheTimelineAndLogsNoNames() async throws {
        let clock = PageClock(10)
        let source = PageSource([
            .init(status: .complete, tiles: [.init(name: "Имя А", isOwn: true), .init(name: "Имя Б", isSpeaking: true)], nodes: 9, depth: 3),
            .init(status: .complete, tiles: [.init(name: "Имя А", isOwn: true), .init(name: "Имя Б", isSpeaking: true)], nodes: 9, depth: 3),
            .init(status: .partial, nodes: 2, depth: 1),
        ])
        let log = PageLog()
        let monitor = self.monitor(source, clock: clock, log: log)
        for time in [10.0, 10.2, 11, 12] {
            clock.set(time)
            monitor.request(self.target)
            await self.drain()
        }
        monitor.stop()
        monitor.stop()
        clock.set(20)
        monitor.request(self.target)
        await self.drain()

        XCTAssertEqual(source.readCount, 3)
        let timeline = try XCTUnwrap(self.timelines.timeline(from: 0, to: 100, during: .always))
        XCTAssertEqual(timeline.turns, [.init(name: "Имя Б", start: 10, end: 11)])
        XCTAssertEqual(timeline.ownNames, ["Имя А"])
        XCTAssertEqual(timeline.dates, DateInterval(start: Date(timeIntervalSince1970: 1010), duration: 2))
        XCTAssertEqual(log.lines, [
            "call_page module=yandex-telemost read=complete tiles=2 named=2 own=true nodes=9 depth=3 styled=0 ms=0",
            "call_page module=yandex-telemost read=partial tiles=0 named=0 own=false nodes=2 depth=1 styled=0 ms=0",
            "call_page_summary module=yandex-telemost reads=3 incomplete=1 speaking=2 turns=1 own=true",
        ])
        XCTAssertFalse(log.lines.joined().contains("Имя"))
    }

    func testStopDuringASlowReadKeepsNothingFromIt() async {
        let gate = DispatchSemaphore(value: 0)
        let source = PageSource([.init(status: .complete, tiles: [.init(name: "Имя А", isSpeaking: true)])], gate: gate)
        let log = PageLog()
        let monitor = self.monitor(source, clock: PageClock(10), log: log)
        monitor.request(self.target)
        monitor.stop()
        gate.signal()
        await self.drain()
        XCTAssertNil(self.timelines.timeline(from: 0, to: 100, during: .always))
        XCTAssertEqual(log.lines, [])
    }

    func testPausedRecordingReadsNoPageAndContinuesAfterwards() async throws {
        let clock = PageClock(10)
        let source = PageSource([self.speaking("Имя Б")])
        let monitor = self.monitor(source, clock: clock, log: PageLog())
        self.pause.setPaused(true, at: 9)
        monitor.request(self.target)
        await self.drain()
        XCTAssertEqual(source.readCount, 0)

        self.pause.setPaused(false, at: 11)
        for time in [12.0, 13] {
            clock.set(time)
            monitor.request(self.target)
            await self.drain()
        }
        monitor.stop()
        XCTAssertEqual(source.readCount, 2)
        let timeline = try XCTUnwrap(self.timelines.timeline(from: 0, to: 100, during: .always))
        XCTAssertEqual(timeline.turns, [.init(name: "Имя Б", start: 12, end: 13)])
        XCTAssertEqual(timeline.resumes, [11])
    }

    func testReadWaitingForItsTurnDoesNotBeginAfterAPause() async {
        for resumes in [false, true] {
            let clock = PageClock(10)
            let source = PageSource([self.speaking("Имя А")])
            let monitor = self.monitor(source, clock: clock, log: PageLog())
            self.queue.suspend()
            monitor.request(self.target)
            self.pause.setPaused(true)
            if resumes { self.pause.setPaused(false) }
            self.queue.resume()
            await self.drain()
            XCTAssertEqual(source.readCount, 0)

            self.pause.setPaused(false)
            clock.set(12)
            monitor.request(self.target)
            await self.drain()
            XCTAssertEqual(source.readCount, 1, "The next read is not blocked")
        }
    }

    func testReadBegunBeforeAPauseIsDropped() async throws {
        for resumes in [false, true] {
            let clock = PageClock(10)
            let pause = self.pause
            let timelines = MeetingCallSpeakerTimelineStore()
            let source = PageSource([self.speaking("Имя А"), self.speaking("Имя Б")])
            let log = PageLog()
            let monitor = self.monitor(source, clock: clock, log: log, timelines: timelines)
            source.onRead {
                pause.setPaused(true)
                if resumes { pause.setPaused(false) }
            }
            monitor.request(self.target)
            await self.drain()
            XCTAssertEqual(source.readCount, 1)
            XCTAssertEqual(log.lines, [])

            source.onRead {}
            pause.setPaused(false)
            for time in [12.0, 13] {
                clock.set(time)
                monitor.request(self.target)
                await self.drain()
            }
            monitor.stop()
            let timeline = try XCTUnwrap(timelines.timeline(from: 0, to: 100, during: .always))
            XCTAssertEqual(timeline.names, ["Имя Б"], "resumed=\(resumes)")
            XCTAssertEqual(timeline.startedAt, 12)
        }
    }

    func testShortPauseBreaksMarksAndPairs() async throws {
        let pair = MeetingCallSpeakerReading(status: .complete, tiles: [
            .init(name: "Имя А", isOwn: true),
            .init(name: "Имя Б", isSpeaking: true, isOnlyOther: true),
        ])
        let undecided = MeetingCallSpeakerReading(
            status: .complete,
            tiles: [.init(name: "Имя А"), .init(name: "Имя Б")],
            showsUser: false
        )
        let unclear = MeetingCallSpeakerReading(status: .partial)
        for reading in [pair, undecided] {
            self.pause.reset()
            let clock = PageClock(10)
            let timelines = MeetingCallSpeakerTimelineStore()
            let source = PageSource([reading, reading, unclear, reading, reading])
            let monitor = self.monitor(source, clock: clock, log: PageLog(), timelines: timelines)
            for time in [10.0, 10.5, 11, 11.5, 12] {
                if time == 11 {
                    self.pause.setPaused(true, at: 10.6)
                    self.pause.setPaused(false, at: 10.9)
                }
                clock.set(time)
                monitor.request(self.target)
                await self.drain()
            }
            monitor.stop()
            let timeline = try XCTUnwrap(timelines.timeline(from: 0, to: 100, during: .always))
            let turns = [
                MeetingCallSpeakerTimeline.Turn(name: "Имя Б", start: 10, end: 10.5),
                MeetingCallSpeakerTimeline.Turn(name: "Имя Б", start: 11.5, end: 12),
            ]
            XCTAssertEqual(timeline.turns, reading == pair ? turns : [])
            XCTAssertEqual(timeline.pairTurns, reading == pair ? turns : [])
            XCTAssertEqual(timeline.undecidedPairs.map(\.start), reading == pair ? [] : [10, 11.5])
            XCTAssertEqual(timeline.undecidedPairs.map(\.end), reading == pair ? [] : [10.5, 12])
            XCTAssertEqual(timeline.resumes, [10.9])
            XCTAssertEqual(timeline.merging(timeline).resumes, [10.9, 10.9])
        }
    }

    func testMicrophoneOfTheCallIsStillObservedDuringAPause() async {
        let probed = self.expectation(description: "microphone probed")
        let probe = SilentProbe()
        probe.onRequest { probed.fulfill() }
        let source = PageSource([self.speaking("Имя А")])
        let observer = MeetingModuleMicrophoneObserver(
            application: MeetingApplicationIdentity(bundleIdentifier: "com.google.Chrome", processID: 42, displayName: "Chrome"),
            snapshot: MeetingCommunicationModuleHost.snapshot,
            probe: probe,
            logger: { _ in },
            speakers: self.monitor(source, clock: PageClock(10), log: PageLog())
        ) { _ in }
        self.pause.setPaused(true)
        observer.start()
        observer.requestPoll()
        await self.fulfillment(of: [probed], timeout: 2)
        await observer.stop()
        await self.drain()
        XCTAssertEqual(source.readCount, 0)
    }

    func testCallObserverDrivesAndStopsThePageReader() async {
        let speakers = PageObserver()
        let requested = self.expectation(description: "page requested")
        speakers.onRequest { requested.fulfill() }
        let application = MeetingApplicationIdentity(bundleIdentifier: "com.google.Chrome", processID: 42, displayName: "Chrome")
        let observer = MeetingModuleMicrophoneObserver(
            application: application,
            snapshot: MeetingCommunicationModuleHost.snapshot,
            probe: SilentProbe(),
            logger: { _ in },
            speakers: speakers
        ) { _ in }
        observer.start()
        observer.requestPoll()
        await self.fulfillment(of: [requested], timeout: 2)
        await observer.stop()
        XCTAssertEqual(speakers.applications, [42])
        XCTAssertEqual(speakers.stops, 1)
    }

    private var target: MeetingCallSpeakerTarget {
        MeetingCallSpeakerTarget(
            application: MeetingApplicationIdentity(bundleIdentifier: "com.google.Chrome", processID: 42, displayName: "Chrome"),
            document: nil,
            modules: MeetingCommunicationModuleHost.snapshot
        )
    }

    private func speaking(_ name: String) -> MeetingCallSpeakerReading {
        MeetingCallSpeakerReading(status: .complete, tiles: [.init(name: name, isSpeaking: true)])
    }

    private func monitor(
        _ source: PageSource,
        clock: PageClock,
        log: PageLog,
        timelines: MeetingCallSpeakerTimelineStore? = nil
    ) -> MeetingCallSpeakerMonitor {
        MeetingCallSpeakerMonitor(
            source: source,
            timelines: timelines ?? self.timelines,
            pause: self.pause,
            queue: self.queue,
            clock: { clock.now },
            now: { Date(timeIntervalSince1970: 1000 + clock.now) },
            logger: { log.append($0) }
        )
    }

    private func drain() async {
        let drained = self.expectation(description: "queue drained")
        self.queue.async { drained.fulfill() }
        await self.fulfillment(of: [drained], timeout: 5)
    }

    private func read(_ root: PageNode, visits: Int = 500) throws -> MeetingCallSpeakerReading {
        let profile = try XCTUnwrap(MeetingCommunicationModuleHost.snapshot.registration(id: "yandex-telemost")?.speakerPage)
        var reader = PageReader(visits: visits)
        var page = MeetingCallSpeakerPage<PageReader>(profile: profile)
        return page.read(root: root, reader: &reader)
    }

    private func readMeet(_ tiles: [PageNode]) throws -> MeetingCallSpeakerReading {
        let profile = try XCTUnwrap(MeetingCommunicationModuleHost.snapshot.registration(id: "google-meet")?.speakerPage)
        var reader = PageReader()
        var page = MeetingCallSpeakerPage<PageReader>(profile: profile)
        return page.read(root: self.page(tiles), reader: &reader)
    }

    private func meetTile(_ value: String, speaking: Bool = false, floating: Bool = false) -> PageNode {
        let marks = speaking ? ["kssMZb", "v5h6Xc"] : []
        let tile = PageNode("AXGroup", ["oZRSLe"], children: [
            PageNode("AXGroup", children: [
                PageNode("AXGroup", ["OFfHfd"], children: [
                    PageNode("AXGroup", ["XEazBc", "adnwBd"], children: [
                        PageNode("AXGroup", children: [PageNode("AXStaticText", value: value)]),
                    ]),
                ]),
                PageNode("AXGroup", ["tC2Wod", "ACcyyc"] + marks),
            ]),
        ])
        return floating ? PageNode("AXGroup", children: [tile]) : PageNode("AXGroup", ["dkjMxf"] + marks.prefix(1), children: [tile])
    }

    private func page(_ tiles: [PageNode], extra: [PageNode] = []) -> PageNode {
        PageNode("AXWebArea", children: [PageNode("AXGroup", ["GoloomParticipantsRenderer"], children: tiles)] + extra)
    }

    private func name(_ value: String) -> PageNode {
        PageNode("AXGroup", ["TextName_x"], children: [PageNode("AXStaticText", value: value)])
    }

    private func tile(_ value: String, own: Bool = false, speaking: Bool = false, extra: [PageNode] = []) -> PageNode {
        PageNode("AXGroup", ["item_x"] + (own ? ["selfView_x"] : []), children: [
            PageNode("AXGroup", ["root_x", "rootTeleMessenger_x"] + (speaking ? ["rootStroke_x"] : [])),
            PageNode("AXGroup", children: [self.name(value)] + extra),
        ])
    }
}

private nonisolated struct PageNode {
    let role: String
    let classes: [String]
    let label: String?
    let value: String?
    let children: [PageNode]

    init(_ role: String, _ classes: [String] = [], label: String? = nil, value: String? = nil, children: [PageNode] = []) {
        self.role = role
        self.classes = classes
        self.label = label
        self.value = value
        self.children = children
    }
}

private nonisolated struct PageReader: MeetingCallSpeakerTreeReading {
    private struct Exhausted: Error {}
    private var visits: Int
    private(set) var valuesRead: [String] = []

    init(visits: Int = 500) { self.visits = visits }

    mutating func visit() throws {
        guard self.visits > 0 else { throw Exhausted() }
        self.visits -= 1
    }

    mutating func text(_ element: PageNode, _ attribute: String) throws -> String? {
        if attribute == kAXRoleAttribute as String { return element.role }
        if attribute == kAXDescriptionAttribute as String { return element.label }
        guard attribute == kAXValueAttribute as String, let value = element.value else { return nil }
        self.valuesRead.append(value)
        return value
    }

    func classes(_ element: PageNode) throws -> [String] { element.classes }
    func pageChildren(_ element: PageNode) throws -> [PageNode] { element.children }
}

private final nonisolated class PageSource: MeetingCallSpeakerReadingSource, @unchecked Sendable {
    private let lock = NSLock()
    private let readings: [MeetingCallSpeakerReading]
    private let gate: DispatchSemaphore?
    private var reads = 0
    private var readHandler: (@Sendable () -> Void)?

    init(_ readings: [MeetingCallSpeakerReading], gate: DispatchSemaphore? = nil) {
        self.readings = readings
        self.gate = gate
    }

    var readCount: Int { self.lock.withLock { self.reads } }

    func onRead(_ handler: @escaping @Sendable () -> Void) { self.lock.withLock { self.readHandler = handler } }

    func read(_: MeetingCallSpeakerTarget) -> (moduleID: String, reading: MeetingCallSpeakerReading)? {
        let (reading, handler) = self.lock.withLock {
            let reading = self.readings[min(self.reads, self.readings.count - 1)]
            self.reads += 1
            return (reading, self.readHandler)
        }
        handler?()
        self.gate?.wait()
        return ("yandex-telemost", reading)
    }
}

private final nonisolated class PageClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval
    init(_ value: TimeInterval) { self.value = value }
    var now: TimeInterval { self.lock.withLock { self.value } }
    func set(_ value: TimeInterval) { self.lock.withLock { self.value = value } }
}

private final nonisolated class PageLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    var lines: [String] { self.lock.withLock { self.values } }
    func append(_ value: String) { self.lock.withLock { self.values.append(value) } }
}

private final nonisolated class PageObserver: MeetingCallSpeakerObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [Int32] = []
    private var stopCount = 0
    private var handler: (@Sendable () -> Void)?

    var applications: [Int32] { self.lock.withLock { self.requests } }
    var stops: Int { self.lock.withLock { self.stopCount } }
    func onRequest(_ handler: @escaping @Sendable () -> Void) { self.lock.withLock { self.handler = handler } }

    func request(_ target: MeetingCallSpeakerTarget) {
        let handler = self.lock.withLock {
            self.requests.append(target.application.processID ?? 0)
            return self.handler
        }
        handler?()
    }

    func stop() { self.lock.withLock { self.stopCount += 1 } }
}

private final nonisolated class SilentProbe: MeetingCommunicationObservationReading, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?

    func onRequest(_ handler: @escaping @Sendable () -> Void) { self.lock.withLock { self.handler = handler } }

    func request(
        application _: MeetingApplicationIdentity,
        boundWindowID _: UInt32?,
        boundDocument _: String?,
        allowFocusedBrowserWindow _: Bool,
        modules _: MeetingCommunicationModuleSnapshot,
        completion: @escaping @Sendable ([MeetingCommunicationObservation]?) -> Void
    ) {
        self.lock.withLock { self.handler }?()
        completion([])
    }

    func ownsFocus(
        application _: MeetingApplicationIdentity,
        windowID _: UInt32,
        boundDocument _: String?,
        documentVersion _: MeetingAXDocumentVersion?
    ) -> Bool { false }
}
