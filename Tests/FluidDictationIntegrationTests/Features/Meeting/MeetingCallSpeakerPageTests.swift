import ApplicationServices
@testable import FluidVoice_Debug
import PichiCallObservation
import XCTest

final class MeetingCallSpeakerPageTests: XCTestCase {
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

    func testTelemostConflictingSelfTilesNeverNameARemoteVoice() throws {
        let button = PageNode("AXButton", label: "Включить микрофон")
        for useClass in [true, false] {
            let controls = useClass ? [] : [button]
            let read = try self.read(self.page([
                self.tile("Имя А", own: useClass, speaking: true, extra: controls),
                self.tile("Имя Б", own: useClass, extra: controls),
                self.tile("Имя В")
            ]))
            XCTAssertEqual(read.tiles.map(\.ambiguousSelf), [true, true, false])
            var timeline = MeetingCallSpeakerTimeline()
            timeline.add(read.tiles, at: 0)
            timeline.add(read.tiles, at: 0.5)
            XCTAssertTrue(timeline.turns.isEmpty)
            timeline.add([], at: 0.8)
            let confirmed = try self.read(self.page([
                self.tile("Имя А", own: true), self.tile("Имя Б", speaking: true), self.tile("Имя В")
            ]))
            timeline.add(confirmed.tiles, at: 1)
            timeline.add(confirmed.tiles, at: 1.5)
            XCTAssertEqual(timeline.turns, [.init(name: "Имя Б", start: 1, end: 1.5)])
        }
    }

    func testSwitchBetweenRemoteSpeakersBreaksOnSimultaneousSpeechAndUnclearSelf() throws {
        var timeline = MeetingCallSpeakerTimeline()
        for (index, active) in [["Б"], ["Б"], ["Б", "В"], ["В"], ["В"], ["А"], ["А"]].enumerated() {
            let reading = try self.read(self.page(["А", "Б", "В"].map {
                self.tile($0, own: $0 == "А", speaking: active.contains($0))
            }))
            timeline.add(reading.tiles, at: Double(index) * 0.5)
        }
        XCTAssertEqual(timeline.turns, [
            .init(name: "Б", start: 0, end: 0.5), .init(name: "В", start: 1, end: 2)
        ])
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

    func testNoNameIsInferredFromUnlabelledTileText() throws {
        let tiles = ["Имя А", "Имя Б"].map { value in
            PageNode("AXGroup", children: [
                PageNode("AXGroup", ["rootTeleMessenger_x"]),
                PageNode("AXGroup", children: [PageNode("AXStaticText", value: value)]),
            ])
        }
        XCTAssertEqual(try self.read(self.page(tiles)).tiles.map(\.name), [nil, nil])
        let toolbar = PageNode("AXStaticText", value: "Участники")
        let single = PageNode("AXGroup", ["rootTeleMessenger_x"])
        XCTAssertEqual(try self.read(self.page([single], extra: [toolbar])).tiles.map(\.name), [nil])
    }

    func testARepeatedLabelIsOneNameAndADeepCornerHidesNobody() throws {
        let repeated = PageNode("AXGroup", ["item_x"], children: [
            PageNode("AXGroup", ["rootTeleMessenger_x"]), self.name("Имя А"), self.name("Имя А"), self.name(""),
        ])
        let deep = (0..<50).reduce(PageNode("AXStaticText", value: "Сообщение")) { child, _ in PageNode("AXGroup", children: [child]) }
        let reading = try self.read(self.page([repeated, self.tile("Имя Б")], extra: [deep]))
        XCTAssertEqual(reading.status, .complete)
        XCTAssertEqual(reading.tiles.map(\.name), ["Имя А", "Имя Б"])
        let different = PageNode("AXGroup", ["item_x"], children: [
            PageNode("AXGroup", ["rootTeleMessenger_x"]), self.name("Имя А"), self.name("Имя В"),
        ])
        XCTAssertEqual(try self.read(self.page([different, self.tile("Имя Б")])).tiles.map(\.name), [nil, "Имя Б"])
    }

    func testInterruptedReadGivesNoPeople() throws {
        let reading = try self.read(self.page([self.tile("Имя А", speaking: true)]), visits: 4)
        XCTAssertEqual(reading.status, .partial)
        XCTAssertEqual(reading.tiles, [])
    }

    func testMeetTilesGiveNamesAndTheSpeaker() throws {
        let tiles = [self.meetTile("Имя А"), self.meetTile("Имя Б", speaking: true), self.meetTile("Имя В")]
        let reading = try self.readMeet(tiles)
        XCTAssertEqual(reading.tiles, [
            MeetingCallSpeakerTile(name: "Имя А"),
            MeetingCallSpeakerTile(name: "Имя Б", isSpeaking: true),
            MeetingCallSpeakerTile(name: "Имя В"),
        ])
    }

    func testMeetCallOfTwoTellsTheOtherPersonFromTheUsersOwnTile() throws {
        let reading = try self.readMeet([self.meetTile("Имя А"), self.meetTile("Имя Б", speaking: true, floating: true)])
        XCTAssertEqual(reading.tiles, [
            MeetingCallSpeakerTile(name: "Имя А"),
            MeetingCallSpeakerTile(name: "Имя Б", isOwn: true, isSpeaking: true),
        ])
        let alike = try self.readMeet([self.meetTile("Имя А"), self.meetTile("Имя Б")])
        XCTAssertFalse(alike.tiles.contains { $0.isOwn })
    }

    func testNestedRoomsAndUnrelatedLabelsNeverSupplyNames() throws {
        let child = PageNode("AXWebArea", children: [self.tile("Other", speaking: true)])
        let page = self.page([self.tile("Local", own: true), self.tile("Remote", speaking: true)], extra: [child])
        var reader = PageReader()
        var parser = MeetingCallSpeakerPage<PageReader>(profile: TelemostCommunicationModule.speakerPage)
        XCTAssertEqual(parser.read(root: page, reader: &reader).tiles.map(\.name), ["Local", "Remote"])
        XCTAssertEqual(reader.valuesRead, ["Local", "Remote"])
        XCTAssertNil(try self.readMeet([self.meetTile("private@example.invalid")]).tiles.first?.name)
        XCTAssertTrue(try self.readMeet([PageNode("AXGroup", ["oZRSLeNotATile"])]).tiles.isEmpty)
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
