#if os(macOS)
import ApplicationServices
import Foundation

nonisolated struct MeetingZoomParticipant: Equatable, Sendable {
    enum Microphone: String, Sendable {
        case on = "mic_on"
        case off = "mic_off"
        case unknown = "mic_unknown"
    }

    let name: String
    let microphone: Microphone
    var active = false
    var frame: CGRect?
}

nonisolated enum MeetingZoomParticipantLabels {
    private static let microphoneOn: Set<String> = ["computer audio unmuted", "звук компьютера включен"]
    private static let microphoneOff: Set<String> = [
        "computer audio muted", "звук компьютера выключен", "звук компьютера отключен",
    ]
    private static let videoStatuses: Set<String> = ["video off", "video on", "видео включено", "видео выключено"]

    private static let activeStatuses: Set<String> = ["active speaker", "активный докладчик", "активный участник"]
    static func tile(_ label: String?) -> MeetingZoomParticipant? {
        guard let label, label.utf8.count <= 1024 else { return nil }
        var end = label.endIndex
        while let comma = label[..<end].lastIndex(of: ",") {
            if let microphone = self.microphone(String(label[label.index(after: comma)..<end])) {
                guard let name = self.validName(String(label[..<comma])) else { return nil }
                let suffix = label[end...].split(separator: ",").map { self.normalized(String($0)) }
                return MeetingZoomParticipant(name: name, microphone: microphone, active: suffix.contains(where: self.activeStatuses.contains))
            }
            end = comma
        }
        guard let comma = label.lastIndex(of: ","),
              self.videoStatuses.contains(self.normalized(String(label[label.index(after: comma)...]))),
              let name = self.validName(String(label[..<comma]))
        else { return nil }
        return MeetingZoomParticipant(name: name, microphone: .unknown)
    }

    private static func microphone(_ value: String) -> MeetingZoomParticipant.Microphone? {
        let value = self.normalized(value)
        if self.microphoneOn.contains(value) { return .on }
        if self.microphoneOff.contains(value) { return .off }
        return nil
    }

    private static func validName(_ value: String) -> String? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return MeetingCallSpeakerTimeline.validName(name) ? name : nil
    }

    private static func normalized(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
            .replacingOccurrences(of: "ё", with: "е")
    }
}

/// Only the bound Zoom meeting window supplies tiles. Do not walk participant
/// panels or use an open microphone as proof that a person spoke.
nonisolated struct MeetingZoomParticipantMonitor: @unchecked Sendable {
    let window: AXUIElement
    let windowID: UInt32
    let processID: Int32
    let frame: CGRect

    func read() async -> [MeetingCallSpeakerTile] {
        await Self.read(frame: self.frame, participants: self.participants) {
            await MeetingZoomSpeakerFrame.capture(windowID: self.windowID, processID: self.processID, frame: self.frame)
        }
    }

    static func read(frame: CGRect, participants: () -> [MeetingZoomParticipant]?,
                     capture: () async -> MeetingZoomWindowImage?) async -> [MeetingCallSpeakerTile] {
        guard !Task.isCancelled, let people = participants() else { return [] }
        if people.contains(where: \.active) { return Self.tiles(people, outlines: nil) }
        guard people.count >= 2, people.contains(where: { $0.microphone == .on }),
              people.allSatisfy({ $0.frame.map(frame.contains) == true }),
              !Task.isCancelled, let image = await capture(), !Task.isCancelled, participants() == people else { return [] }
        let outlines = MeetingZoomSpeakerFrame.outlines(in: image, window: frame, tiles: people.compactMap(\.frame))
        return Self.tiles(people, outlines: outlines)
    }

    static func tiles(_ people: [MeetingZoomParticipant], outlines: [MeetingZoomSpeakerFrame.Outline]?) -> [MeetingCallSpeakerTile] {
        if let outlines, outlines.count != people.count { return [] }
        let marked = people.indices.filter { people[$0].active || outlines?[$0].isFramed == true }
        return people.indices.map { index in
            MeetingCallSpeakerTile(name: people[index].name,
                isSpeaking: marked.count == 1 && marked.first == index && people[index].microphone == .on)
        }
    }

    private func participants() -> [MeetingZoomParticipant]? {
        guard AXIsProcessTrusted() else { return nil }
        var reader = MeetingMuteControlLocator.Reader()
        do {
            guard try reader.string(self.window, kAXIdentifierAttribute as String) == "zm.meeting.window.main",
                  try reader.frame(self.window) == self.frame else { return nil }
            return try Self.participants(window: self.window, reader: &reader)
        } catch { return nil }
    }

    static func participants<R: MeetingZoomParticipantTreeReading>(window: R.Element, reader: inout R) throws -> [MeetingZoomParticipant]? {
        var pending = [(window, 0)]
        var tiles: [MeetingZoomParticipant] = []
        while let (element, depth) = pending.popLast() {
            let role = try reader.role(element)
            if ["AXTabGroup", "AXVideoRender", "AXVideoRenderer"].contains(role) {
                let label = try reader.text(element, kAXDescriptionAttribute as String)
                guard var tile = MeetingZoomParticipantLabels.tile(label), tiles.count < 32 else { return nil }
                tile.frame = try reader.frame(element)
                tiles.append(tile)
                continue
            }
            guard depth < 4, ["AXWindow", "AXGroup", "AXSplitGroup", "AXScrollArea"].contains(role) else { continue }
            pending += try reader.children(element).reversed().map { ($0, depth + 1) }
        }
        return tiles
    }
}

nonisolated protocol MeetingZoomParticipantTreeReading {
    associatedtype Element
    mutating func role(_ element: Element) throws -> String
    mutating func text(_ element: Element, _ attribute: String) throws -> String?
    mutating func children(_ element: Element) throws -> [Element]
    mutating func frame(_ element: Element) throws -> CGRect?
}

extension MeetingMuteControlLocator.Reader: MeetingZoomParticipantTreeReading {
    mutating func text(_ element: AXUIElement, _ attribute: String) throws -> String? {
        MeetingCommunicationAXValue.string(try self.value(element, attribute))
    }
}
#endif
