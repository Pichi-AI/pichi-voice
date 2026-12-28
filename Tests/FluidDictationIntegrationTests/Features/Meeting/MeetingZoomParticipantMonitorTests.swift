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

    func testGallerySkipsPanelAndRejectsIncompleteOrUnrecognizedTiles() throws {
        var reader = NodeReader(visits: 100)
        let people = try MeetingZoomParticipantMonitor.participants(window: self.zoomWindow(), reader: &reader)
        XCTAssertEqual(people, [self.person("Имя А", .off), self.person("Имя Б", .on)])
        let window = Node("AXWindow", children: [Node("AXTabGroup", description: "Unknown")])
        XCTAssertNil(try MeetingZoomParticipantMonitor.participants(window: window, reader: &reader))
        var failed = NodeReader(visits: 1)
        XCTAssertThrowsError(try MeetingZoomParticipantMonitor.participants(window: self.zoomWindow(), reader: &failed))
    }

    func testOutlineOrExplicitStatusMustAgreeWithAnOpenMicrophone() throws {
        let image = try XCTUnwrap(SyntheticZoomWindow.image(framed: 1))
        let outlines = try XCTUnwrap(MeetingZoomSpeakerFrame.outlines(in: image, window: SyntheticZoomWindow.frame, tiles: SyntheticZoomWindow.tiles))
        let users = [self.person("A", .on), self.person("B", .on), self.person("C", .off)]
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
            XCTAssertEqual(MeetingZoomParticipantMonitor.tiles([speaker], outlines: nil).first?.isSpeaking, true)
        }
    }

    func testSyntheticZoomFrameIsDiscardedAfterLayoutChangeOrDeniedAccess() async throws {
        let image = try XCTUnwrap(SyntheticZoomWindow.image(framed: 1))
        let frame = SyntheticZoomWindow.frame
        let people = SyntheticZoomWindow.tiles.enumerated().map { index, rect in
            MeetingZoomParticipant(name: "Tile \(index)", microphone: .on, frame: rect)
        }
        let valid = await MeetingZoomParticipantMonitor.read(frame: frame, participants: { people }, capture: { image })
        XCTAssertEqual(valid.filter(\.isSpeaking).compactMap(\.name), ["Tile 1"])
        var moved = people
        let changed = await MeetingZoomParticipantMonitor.read(frame: frame, participants: { moved }) {
            moved.swapAt(0, 1)
            return image
        }
        XCTAssertTrue(changed.isEmpty)
        let denied = await MeetingZoomParticipantMonitor.read(frame: frame, participants: { people }, capture: { nil })
        XCTAssertTrue(denied.isEmpty)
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

    private func person(_ name: String, _ microphone: MeetingZoomParticipant.Microphone) -> MeetingZoomParticipant {
        MeetingZoomParticipant(name: name, microphone: microphone)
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
    let children: [Node]
    let frame: CGRect?

    init(_ role: String, description: String? = nil, value: String? = nil, children: [Node] = [], frame: CGRect? = nil) {
        self.role = role
        self.description = description
        self.value = value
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
        if attribute == kAXDescriptionAttribute as String { return element.description }
        if attribute == kAXValueAttribute as String { return element.value }
        return nil
    }

    func children(_ element: Node) throws -> [Node] { element.children }
    func frame(_ element: Node) throws -> CGRect? { element.frame }
}
