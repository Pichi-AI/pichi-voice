#if os(macOS)
import ApplicationServices
import Foundation

nonisolated struct MeetingZoomParticipant: Equatable, Sendable {
    enum Microphone: String, Sendable {
        case on = "mic_on"
        case off = "mic_off"
        case unknown = "mic_unknown"
    }

    let name: String?
    let microphone: Microphone
    var active = false
    var frame: CGRect?
    var isOwn = false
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

    /// Only a renderer's separate status-only field can identify the local tile.
    /// A name or a combined label, including one that ends in "(me)", cannot.
    static func renderer(description: String?, value: String?) -> MeetingZoomParticipant? {
        guard (description?.utf8.count ?? 0) <= 1024, (value?.utf8.count ?? 0) <= 1024 else { return nil }
        let status = MeetingZoomMuteStatusObserver.selfTileState
        let primary = status(description)
        let secondary = status(value)
        guard let local = primary ?? secondary else { return self.tile(description) }
        guard secondary == nil || secondary == local else { return nil }
        let microphone: MeetingZoomParticipant.Microphone = local == .muted ? .off : .on
        let label = primary == nil ? description : value
        if var tile = self.tile(label) {
            guard status(tile.name) == nil, tile.microphone == microphone else { return nil }
            tile.isOwn = true
            return tile
        }
        // The local renderer may expose only its own audio status, without a name.
        guard label == nil || label?.isEmpty == true || primary == secondary else { return nil }
        return MeetingZoomParticipant(name: nil, microphone: microphone, isOwn: true)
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
/// panels or use an open microphone as proof that a person spoke. The gallery often does
/// not say which tile is the user's; the timeline finds it out from the rest of the call.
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
        guard !Task.isCancelled, let people = participants(), !Task.isCancelled else { return [] }
        if people.contains(where: \.active) || !self.areDistinct(people) { return Self.tiles(people, outlines: nil) }
        // Without an image nobody is known to speak, but a third tile still has to count.
        let present = Self.tiles(people, outlines: nil).map(\.silent)
        guard people.contains(where: { !$0.isOwn && $0.microphone != .off }),
              people.allSatisfy({ $0.frame.map(frame.contains) == true }) else { return present }
        let captured = await capture()
        guard !Task.isCancelled, participants() == people else { return [] }
        // A call of two often draws no outline, so it does not depend on the image.
        guard let image = captured else { return people.count == 2 ? Self.tiles(people, outlines: nil) : present }
        let outlines = MeetingZoomSpeakerFrame.outlines(in: image, window: frame, tiles: people.compactMap(\.frame))
        return Self.tiles(people, outlines: outlines)
    }

    private static func areDistinct(_ people: [MeetingZoomParticipant]) -> Bool {
        guard people.count >= 2, people.lazy.filter(\.isOwn).count <= 1 else { return false }
        // A status-only renderer and a named AX group can describe the same
        // tile. An explicit speech marker cannot disambiguate that geometry.
        var seen = Set<CGRect>()
        for person in people {
            guard let rect = person.frame, !rect.isEmpty else { continue }
            guard seen.insert(rect).inserted else { return false }
        }
        return true
    }

    static func tiles(_ people: [MeetingZoomParticipant], outlines: [MeetingZoomSpeakerFrame.Outline]?) -> [MeetingCallSpeakerTile] {
        if let outlines, outlines.count != people.count { return [] }
        let distinct = self.areDistinct(people)
        let marked = people.indices.filter { people[$0].active || outlines?[$0].isFramed == true }
        return people.indices.map { index in
            let tile = people[index]
            let audible = distinct && tile.microphone != .off
            return MeetingCallSpeakerTile(
                name: tile.name,
                isOwn: tile.isOwn,
                isSpeaking: audible && marked.count == 1 && marked.first == index,
                ambiguousSelf: !distinct && !tile.isOwn,
                isOnlyOther: distinct && tile.microphone == .on && !tile.isOwn && people.count == 2 && marked.isEmpty,
                microphoneOn: tile.microphone == .unknown ? nil : tile.microphone == .on
            )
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
            try Task.checkCancellation()
            let role = try reader.role(element)
            if ["AXTabGroup", "AXVideoRender", "AXVideoRenderer"].contains(role) {
                guard tiles.count < 32 else { return nil }
                let label = try reader.text(element, kAXDescriptionAttribute as String)
                let roleLabel = role == "AXTabGroup" ? try reader.text(element, kAXRoleDescriptionAttribute as String) : nil
                let participant: MeetingZoomParticipant?
                if MeetingZoomMuteStatusObserver.isVideoRenderer(role: role, description: roleLabel) {
                    let value = try reader.text(element, kAXValueAttribute as String)
                    participant = MeetingZoomParticipantLabels.renderer(description: label, value: value)
                } else {
                    participant = MeetingZoomParticipantLabels.tile(label)
                }
                // A tile with an unknown status still counts as a person; a group of another kind can hold tiles.
                let isPerson = role != "AXTabGroup" || label?.contains(",") == true
                if var tile = participant ?? (isPerson ? .init(name: nil, microphone: .unknown) : nil) {
                    tile.frame = try reader.frame(element)
                    tiles.append(tile)
                    continue
                }
            }
            guard depth < 4, ["AXWindow", "AXGroup", "AXSplitGroup", "AXScrollArea", "AXTabGroup"].contains(role) else { continue }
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
