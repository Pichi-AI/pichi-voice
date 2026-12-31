import ApplicationServices
import XCTest
@testable import FluidVoice_Debug

final class MeetingZoomParticipantMonitorTests: XCTestCase {
    private typealias Labels = MeetingZoomParticipantLabels
    func testTileLabelSuppliesNameAndMicrophoneInBothLanguages() {
        XCTAssertEqual(Labels.tile("Имя А, Звук компьютера включен, Video off"), self.person("Имя А", .on))
        XCTAssertEqual(Labels.tile("Имя А, Звук компьютера выключен, Video off"), self.person("Имя А", .off))
        XCTAssertEqual(Labels.tile("Имя А, Звук компьютера отключён"), self.person("Имя А", .off))
        XCTAssertEqual(Labels.tile("Person A, Computer audio unmuted, Video off"), self.person("Person A", .on))
        XCTAssertEqual(Labels.tile("Person A, Computer audio muted"), self.person("Person A", .off))
    }

    func testTileNameKeepsCommasAndStatusWordsChosenByThePerson() {
        XCTAssertEqual(Labels.tile("Фамилия, Имя, Звук компьютера включен"), self.person("Фамилия, Имя", .on))
        XCTAssertEqual(Labels.tile("Фамилия,Имя, Звук компьютера включен"), self.person("Фамилия,Имя", .on))
        XCTAssertEqual(
            Labels.tile("Person, Computer audio muted, Computer audio unmuted"),
            self.person("Person, Computer audio muted", .on)
        )
    }

    func testUnknownTileLabelDoesNotInventAParticipant() {
        for label in [nil, "", "Имя А", "Имя А, Новый статус", "Video off", "Звук компьютера включен", ", Звук компьютера включен"] {
            XCTAssertNil(Labels.tile(label), label ?? "nil")
        }
    }

    func testTileWithoutComputerAudioStillCountsAsAPerson() {
        XCTAssertEqual(Labels.tile("Имя А, Video off"), self.person("Имя А", .unknown))
    }

    func testGallerySkipsPanelAndCountsUnrecognizedTiles() throws {
        var reader = NodeReader(visits: 100)
        let people = try MeetingZoomParticipantMonitor.participants(window: self.zoomWindow(), reader: &reader)
        XCTAssertEqual(people, [self.person("Имя А", .off), self.person("Имя Б", .on)])
        // A person with an unknown status still counts, another tab group does not hide the tiles in it.
        let window = Node("AXWindow", children: [
            Node("AXTabGroup", description: "Имя В, Подключение"), Node("AXVideoRender"),
            Node("AXTabGroup", description: "Unknown", children: [Node("AXTabGroup", description: "Имя Б, Computer audio muted")]),
        ])
        XCTAssertEqual(try MeetingZoomParticipantMonitor.participants(window: window, reader: &reader), [
            .init(name: nil, microphone: .unknown), .init(name: nil, microphone: .unknown), self.person("Имя Б", .off),
        ])
        var failed = NodeReader(visits: 1)
        XCTAssertThrowsError(try MeetingZoomParticipantMonitor.participants(window: self.zoomWindow(), reader: &failed))
    }

    func testOutlineOrExplicitStatusMustAgreeWithAnOpenMicrophone() throws {
        let image = try XCTUnwrap(SyntheticZoomWindow.image(framed: 1))
        let outlines = try XCTUnwrap(MeetingZoomSpeakerFrame.outlines(in: image, window: SyntheticZoomWindow.frame, tiles: SyntheticZoomWindow.tiles))
        let users = [self.person("A", .on, own: true), self.person("B", .on), self.person("C", .off)]
        let tiles = MeetingZoomParticipantMonitor.tiles(users, outlines: outlines)
        XCTAssertEqual(tiles.filter(\.isSpeaking).compactMap(\.name), ["B"])
        var muted = users
        muted[1] = self.person("B", .off)
        XCTAssertFalse(MeetingZoomParticipantMonitor.tiles(muted, outlines: outlines).contains(where: \.isSpeaking))
        XCTAssertFalse(MeetingZoomParticipantMonitor.tiles(muted, outlines: nil).contains(where: \.isSpeaking))
        let double = [outlines[1], outlines[1], outlines[0]]
        XCTAssertFalse(MeetingZoomParticipantMonitor.tiles(users, outlines: double).contains(where: \.isSpeaking))
        XCTAssertTrue(MeetingZoomParticipantMonitor.tiles(users, outlines: []).isEmpty)
        for label in ["B, Computer audio unmuted, Video off, active speaker", "B, Звук компьютера включён, Активный докладчик"] {
            let speaker = try XCTUnwrap(Labels.tile(label))
            let alone = MeetingZoomParticipantMonitor.tiles([speaker], outlines: nil)
            XCTAssertEqual(alone, [.init(name: "B", ambiguousSelf: true, microphoneOn: true)])
            let confirmed = MeetingZoomParticipantMonitor.tiles([speaker, self.person("A", .off, own: true)], outlines: nil)
            XCTAssertEqual(confirmed.filter(\.isSpeaking).compactMap(\.name), ["B"])
        }
    }

    func testOnlySeparateRendererMetadataCanIdentifyTheLocalTile() throws {
        let local = Node("AXVideoRender", description: "Лена, Звук компьютера включён, Видео выключено", value: "Звук компьютера включен")
        let other = Node("AXTabGroup", description: "Pat (me), Computer audio unmuted, Active speaker", value: "Computer audio unmuted")
        let people = try self.read([other, local])
        XCTAssertEqual(people.map(\.isOwn), [false, true])
        XCTAssertEqual(people.compactMap(\.name), ["Pat (me)", "Лена"])
        XCTAssertEqual(Labels.renderer(description: local.value, value: local.description), people[1])
        let anonymous = try self.read([Node("AXVideoRenderer", description: "Computer audio muted"), other])
        XCTAssertTrue(anonymous[0].isOwn)
        XCTAssertNil(anonymous[0].name)
        XCTAssertEqual(Labels.renderer(description: nil, value: "Computer audio muted"), anonymous[0])
        XCTAssertNil(Labels.renderer(description: "X, Computer audio muted", value: "Computer audio unmuted"))
        XCTAssertNil(Labels.renderer(description: "Computer audio unmuted", value: "X, Computer audio muted"))
        XCTAssertNil(Labels.renderer(description: "Computer audio muted, Computer audio muted", value: "Computer audio muted"))
        XCTAssertNil(Labels.renderer(description: "Computer audio muted", value: "Computer audio unmuted"))
        XCTAssertNil(Labels.renderer(description: "Computer audio muted", value: "Unexpected metadata"))
        XCTAssertNil(Labels.renderer(description: "Computer audio muted", value: String(repeating: "a", count: 1025)))
        XCTAssertFalse(try self.read([other])[0].isOwn)
    }

    func testTabGroupUsesRoleDescriptionAndNeverTreatsANameOrPanelAsLocalEvidence() throws {
        let named = "Alex, Computer audio unmuted"
        for role in ["video render", "Video Renderer"] {
            let tile = Node("AXTabGroup", description: named, value: "Computer audio unmuted", roleDescription: role)
            let result = try self.read([tile])
            XCTAssertEqual(result, [self.person("Alex", .on, own: true)])
        }
        let imitation = Node("AXTabGroup", description: "Alex (Me), Computer audio unmuted", value: "Computer audio unmuted", roleDescription: "group")
        XCTAssertFalse(try self.read([imitation])[0].isOwn)
        var reader = NodeReader(visits: 100)
        let gallery = try XCTUnwrap(MeetingZoomParticipantMonitor.participants(window: self.zoomWindow(), reader: &reader))
        XCTAssertFalse(gallery.contains(where: \.isOwn))
    }

    @MainActor
    func testOnlyConfirmedRemoteZoomTurnsCanNameApplicationAudio() throws {
        let local = Node("AXVideoRenderer", description: "Alex, Computer audio unmuted", value: "Computer audio unmuted")
        let localTalking = Node("AXVideoRenderer", description: "Alex, Computer audio unmuted, Active speaker", value: "Computer audio unmuted")
        let speaker = Node("AXTabGroup", description: "B, Computer audio unmuted, Active speaker")
        let unknown = Node("AXTabGroup", description: "Alex (me), Computer audio unmuted")
        let duplicate = Node("AXTabGroup", description: "  ALEX, Computer audio unmuted, Active speaker")
        let silent = Node("AXTabGroup", description: "B, Computer audio unmuted")
        let cases: [([Node], String?)] = [
            ([speaker], nil), ([unknown, speaker], "B"), ([localTalking], nil),
            ([localTalking, silent], nil), ([localTalking, speaker], nil),
            ([local, localTalking, speaker], nil), ([local, duplicate], nil),
            ([local, speaker], "B"), ([speaker, local], "B"),
        ]
        for (nodes, expected) in cases {
            let people = try self.read(nodes)
            let tiles = MeetingZoomParticipantMonitor.tiles(people, outlines: nil)
            var timeline = MeetingCallSpeakerTimeline()
            for tick in 0...5 { timeline.add(tiles, at: Double(tick)) }
            var call = PichiMeetingUIFixtures.session("Zoom", state: .completed, mode: .onlineCall)
            var audio = PichiMeetingUICoordinators.microphoneTrack()
            audio.kind = .applicationAudio
            call.audioTracks = [audio]
            call = PichiMeetingUIFixtures.withTranscript(call, names: ["Speaker 1"])
            call.speakers[0].trackKind = .applicationAudio
            call.speakers[0].generatedParticipantNumber = 1
            let count = MeetingCallSpeakerNamer.applyTimeline(to: &call, timeline: timeline)
            XCTAssertEqual(count, expected == nil ? 0 : 1, "\(tiles)")
            XCTAssertEqual(call.speakers[0].displayName, expected ?? "Speaker 1")
        }
    }

    func testOneTileExposedByTwoRenderersCannotSupplyAnActiveRemoteName() async throws {
        let frame = CGRect(x: 0, y: 0, width: 600, height: 360)
        var local = try XCTUnwrap(Labels.renderer(description: "Computer audio unmuted", value: nil))
        local.frame = frame
        var alias = try XCTUnwrap(Labels.tile("Local, Computer audio unmuted, Active speaker"))
        alias.frame = frame
        let sample = MeetingZoomParticipantMonitor.tiles([local, alias], outlines: nil)
        XCTAssertTrue(sample[0].isOwn)
        XCTAssertFalse(sample[1].isSpeaking)
        XCTAssertTrue(sample[1].ambiguousSelf)
        let read = await MeetingZoomParticipantMonitor.read(frame: frame, participants: { [local, alias] in [local, alias] }) {
            XCTFail("Duplicate tiles should not require image capture")
            return nil
        }
        XCTAssertEqual(read, sample)
        alias.frame = frame.offsetBy(dx: frame.width, dy: 0)
        XCTAssertTrue(MeetingZoomParticipantMonitor.tiles([local, alias], outlines: nil)[1].isSpeaking)
    }

    func testACallOfTwoNeedsNoImageAndMarksTheOwnTile() async throws {
        let frame = SyntheticZoomWindow.frame
        let people = (0...1).map { index in
            MeetingZoomParticipant(name: "Tile \(index)", microphone: .on, frame: SyntheticZoomWindow.tiles[index], isOwn: index == 0)
        }
        let denied = await MeetingZoomParticipantMonitor.read(frame: frame, participants: { people }, capture: { nil })
        XCTAssertEqual(denied, [.init(name: "Tile 0", isOwn: true, microphoneOn: true), .init(name: "Tile 1", isOnlyOther: true, microphoneOn: true)])
        var left = people
        let changed = await MeetingZoomParticipantMonitor.read(frame: frame, participants: { left }) {
            left.removeLast()
            return nil
        }
        XCTAssertTrue(changed.isEmpty)
        let image = try XCTUnwrap(SyntheticZoomWindow.image(framed: 0))
        let framed = await MeetingZoomParticipantMonitor.read(frame: frame, participants: { people }, capture: { image })
        XCTAssertEqual(framed, [.init(name: "Tile 0", isOwn: true, isSpeaking: true, microphoneOn: true), .init(name: "Tile 1", microphoneOn: true)])
        var muted = people
        muted[1] = MeetingZoomParticipant(name: "Tile 1", microphone: .off, frame: people[1].frame)
        XCTAssertFalse(MeetingZoomParticipantMonitor.tiles(muted, outlines: nil).contains(where: \.isOnlyOther))
        XCTAssertFalse(MeetingZoomParticipantMonitor.tiles(people + [muted[1]], outlines: nil).contains(where: \.isOnlyOther))
    }

    func testGalleryWithoutTheUsersTileStillMarksWhoSpeaks() async throws {
        let people = SyntheticZoomWindow.tiles.enumerated().map { index, rect in
            MeetingZoomParticipant(name: "Tile \(index)", microphone: .on, frame: rect)
        }
        let image = try XCTUnwrap(SyntheticZoomWindow.image(framed: 0))
        let tiles = await MeetingZoomParticipantMonitor.read(frame: SyntheticZoomWindow.frame, participants: { people }) { image }
        XCTAssertEqual(tiles.map(\.name), people.map(\.name))
        XCTAssertEqual(tiles.filter(\.isSpeaking).map(\.name), ["Tile 0"])
        XCTAssertFalse(tiles.contains { $0.isOwn || $0.ambiguousSelf })
        let pair = MeetingZoomParticipantMonitor.tiles(Array(people.prefix(2)), outlines: nil)
        XCTAssertEqual(pair.map(\.isOnlyOther), [true, true], "Either could be the user.")
        let outlines = try XCTUnwrap(MeetingZoomSpeakerFrame.outlines(in: image, window: SyntheticZoomWindow.frame, tiles: SyntheticZoomWindow.tiles))
        var local = people
        local[0].isOwn = true
        XCTAssertEqual(MeetingZoomParticipantMonitor.tiles(local, outlines: outlines).filter(\.isSpeaking).map(\.isOwn), [true])
        local[1].isOwn = true
        XCTAssertFalse(MeetingZoomParticipantMonitor.tiles(local, outlines: outlines).contains(where: \.isSpeaking))
    }

    func testSyntheticZoomFrameIsDiscardedAfterLayoutChangeOrDeniedAccess() async throws {
        let image = try XCTUnwrap(SyntheticZoomWindow.image(framed: 1))
        let frame = SyntheticZoomWindow.frame
        let people = SyntheticZoomWindow.tiles.enumerated().map { index, rect in
            MeetingZoomParticipant(name: "Tile \(index)", microphone: .on, frame: rect, isOwn: index == 0)
        }
        let valid = await MeetingZoomParticipantMonitor.read(frame: frame, participants: { people }, capture: { image })
        XCTAssertEqual(valid.filter(\.isSpeaking).compactMap(\.name), ["Tile 1"])
        var moved = people
        let changed = await MeetingZoomParticipantMonitor.read(frame: frame, participants: { moved }) {
            moved.swapAt(0, 1)
            return image
        }
        XCTAssertTrue(changed.isEmpty)
        var lostOwner = people
        let stale = await MeetingZoomParticipantMonitor.read(frame: frame, participants: { lostOwner }) {
            lostOwner[0].isOwn = false
            return image
        }
        XCTAssertTrue(stale.isEmpty, "A stable layout cannot make the previous self marker current.")
        let denied = await MeetingZoomParticipantMonitor.read(frame: frame, participants: { people }, capture: { nil })
        XCTAssertEqual(denied, people.map { .init(name: $0.name, isOwn: $0.isOwn, microphoneOn: true) }, "Present, but nobody speaks.")
        var timeline = MeetingCallSpeakerTimeline()
        for second in 0...5 { timeline.add([.init(name: "Tile 0", isOwn: true), .init(name: "Tile 1", isOnlyOther: true)], at: Double(second)) }
        XCTAssertTrue(timeline.hasOneOtherPerson)
        timeline.addPresence(denied, at: 6)
        XCTAssertFalse(timeline.hasOneOtherPerson, "A third tile counts although the image was refused.")
        XCTAssertEqual(timeline.turns.count, 1)
        let absent = await MeetingZoomParticipantMonitor.read(frame: frame, participants: { nil }) {
            XCTFail("No capture without tiles")
            return nil
        }
        XCTAssertTrue(absent.isEmpty)
        var marked = people
        marked[2].active = true
        let direct = await MeetingZoomParticipantMonitor.read(frame: frame, participants: { marked }) {
            XCTFail("Explicit status needs no image")
            return nil
        }
        XCTAssertEqual(direct.filter(\.isSpeaking).compactMap(\.name), ["Tile 2"])
    }

    private func read(_ nodes: [Node]) throws -> [MeetingZoomParticipant] {
        var reader = NodeReader(visits: 100)
        return try XCTUnwrap(MeetingZoomParticipantMonitor.participants(window: Node("AXWindow", children: nodes), reader: &reader))
    }

    private func person(_ name: String, _ microphone: MeetingZoomParticipant.Microphone, own: Bool = false) -> MeetingZoomParticipant {
        MeetingZoomParticipant(name: name, microphone: microphone, isOwn: own)
    }

    private func panelRow(_ name: String) -> Node {
        Node("AXCell", children: [
            Node("AXStaticText", value: name),
            Node("AXButton", description: "Звук"),
            Node("AXImage", description: "Значок звука"),
        ])
    }

    private func zoomWindow() -> Node {
        Node("AXWindow", children: [
            Node("AXGroup", description: "Вид галереи (grid view)", children: [
                Node("AXTabGroup", description: "Имя А, Звук компьютера выключен, Video off"),
                Node("AXTabGroup", description: "Имя Б, Звук компьютера включен, Video off", children: [
                    Node("AXButton", description: "Имя Б"),
                ]),
            ]),
            Node("AXButton", description: "Завершить"),
            Node("AXScrollArea", children: [
                Node("AXOutline", description: "Список участников", children: [
                    self.panelRow("Имя А (Организатор, я)"),
                    self.panelRow("Имя Б"),
                ]),
            ]),
        ])
    }

}

private nonisolated struct Node {
    let role: String
    let description: String?
    let value: String?
    let roleDescription: String?
    let children: [Node]
    let frame: CGRect?

    init(_ role: String, description: String? = nil, value: String? = nil,
         roleDescription: String? = nil, children: [Node] = [], frame: CGRect? = nil) {
        self.role = role
        self.description = description
        self.value = value
        self.roleDescription = roleDescription
        self.children = children
        self.frame = frame
    }
}

private nonisolated struct NodeReader: MeetingZoomParticipantTreeReading {
    private struct Exhausted: Error {}
    private var visits: Int

    init(visits: Int) { self.visits = visits }

    mutating func role(_ element: Node) throws -> String {
        guard self.visits > 0 else { throw Exhausted() }
        self.visits -= 1
        return element.role
    }

    func text(_ element: Node, _ attribute: String) throws -> String? {
        if attribute == kAXRoleAttribute as String { return element.role }
        if attribute == kAXRoleDescriptionAttribute as String { return element.roleDescription }
        if attribute == kAXDescriptionAttribute as String { return element.description }
        if attribute == kAXValueAttribute as String { return element.value }
        return nil
    }

    func children(_ element: Node) throws -> [Node] { element.children }
    func frame(_ element: Node) throws -> CGRect? { element.frame }
}
