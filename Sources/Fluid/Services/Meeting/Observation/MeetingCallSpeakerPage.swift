#if os(macOS)
import ApplicationServices
import Foundation

nonisolated struct MeetingCallSpeakerPageProfile: Equatable, Sendable {
    let nameClass: String
    let markerClass: String
    var speakingClasses: [String] = []
    var marksSpeakerInsideTile = false
    var ownTileClass: String? = nil
    var ownTileControls: Set<String> = []
    var otherTileClass: String? = nil
}

nonisolated struct MeetingCallSpeakerTile: Equatable, Sendable {
    var name: String?
    var isOwn = false
    var isSpeaking = false
    /// A moderator can see controls on several tiles, or a transition can
    /// briefly leave two self tiles. Neither one can safely name a remote voice.
    var ambiguousSelf = false
    /// The other person of a native call that shows exactly two tiles and no speaking marker.
    /// Both tiles carry it while the call does not say which one is the user's. It names nobody
    /// in a call that ever showed a third person.
    var isOnlyOther = false
    /// The microphone state the call shows on the tile, when it shows one.
    var microphoneOn: Bool? = nil

    var silent: Self {
        var tile = self
        tile.isSpeaking = false
        tile.isOnlyOther = false
        return tile
    }
}

nonisolated struct MeetingCallSpeakerReading: Equatable, Sendable {
    enum Status: String, Sendable {
        case complete, partial
    }

    var status: Status
    var tiles: [MeetingCallSpeakerTile] = []
}

nonisolated protocol MeetingCallSpeakerTreeReading {
    associatedtype Element
    mutating func visit() throws
    mutating func text(_ element: Element, _ attribute: String) throws -> String?
    mutating func classes(_ element: Element) throws -> [String]
    mutating func pageChildren(_ element: Element) throws -> [Element]
}

extension MeetingMuteControlLocator.Reader: MeetingCallSpeakerTreeReading {
    mutating func classes(_ element: AXUIElement) throws -> [String] {
        try self.value(element, "AXDOMClassList") as? [String] ?? []
    }

    mutating func pageChildren(_ element: AXUIElement) throws -> [AXUIElement] {
        let children = try self.value(element, kAXChildrenAttribute as String) as? [AXUIElement] ?? []
        return children.count <= 64 ? children : []
    }
}

nonisolated struct MeetingCallSpeakerPage<Reader: MeetingCallSpeakerTreeReading> {
    private struct Node {
        let element: Reader.Element
        let parent: Int?
        let role: String
        let classes: [String]
    }

    private static var skippedRoles: Set<String> {
        [
            "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXMenu", "AXMenuBar",
            "AXList", "AXTable", "AXOutline", "AXWebArea",
        ]
    }

    private static var maximumDepth: Int { 40 }
    private static var maximumMarkerClimb: Int { 3 }

    let profile: MeetingCallSpeakerPageProfile
    private var nodes: [Node] = []
    private var children: [[Int]] = []

    init(profile: MeetingCallSpeakerPageProfile) { self.profile = profile }

    mutating func read(root: Reader.Element, reader: inout Reader) -> MeetingCallSpeakerReading {
        self.nodes = []
        self.children = []
        defer { self.nodes = []; self.children = [] }
        do {
            var pending: [(element: Reader.Element, parent: Int?, depth: Int)] = [(root, nil, 0)]
            while let item = pending.popLast() {
                try reader.visit()
                let role = try reader.text(item.element, kAXRoleAttribute as String) ?? ""
                if item.parent != nil, Self.skippedRoles.contains(role) { continue }
                let isLeaf = role == "AXStaticText" || role == "AXButton"
                let classes = isLeaf ? [] : try reader.classes(item.element)
                let index = self.nodes.count
                self.nodes.append(Node(element: item.element, parent: item.parent, role: role, classes: classes))
                self.children.append([])
                if let parent = item.parent { self.children[parent].append(index) }
                guard !isLeaf else { continue }
                // Deeper content holds no tile. One such corner of a page must not hide every participant.
                guard item.depth < Self.maximumDepth else { continue }
                for child in try reader.pageChildren(item.element).reversed() {
                    pending.append((element: child, parent: index, depth: item.depth + 1))
                }
            }
            let tiles = try self.markedTiles(self.profile.markerClass, reader: &reader)
            return .init(status: .complete, tiles: tiles)
        } catch {
            return .init(status: .partial)
        }
    }

    private func markedTiles(_ markerClass: String, reader: inout Reader) throws -> [MeetingCallSpeakerTile] {
        let markers = self.nodes.indices.filter { self.has(markerClass, at: $0) }
        let owned = self.owners(of: markers)
        var tiles: [MeetingCallSpeakerTile] = []
        var controlled: [Int] = []
        var others: [Int] = []
        for marker in markers {
            var tile = MeetingCallSpeakerTile()
            let marked = self.profile.marksSpeakerInsideTile ? self.subtree(marker) : [marker]
            tile.isSpeaking = marked.contains { node in self.profile.speakingClasses.contains { self.has($0, at: node) } }
            let areas = self.areas(from: marker, limit: Self.maximumMarkerClimb, owned: owned)
            if let otherTileClass = self.profile.otherTileClass, areas.contains(where: { self.has(otherTileClass, at: $0) }) {
                others.append(tiles.count)
            }
            if let ownTileClass = self.profile.ownTileClass {
                tile.isOwn = areas.contains { self.has(ownTileClass, at: $0) }
            }
            let labelled = areas.map { self.subtree($0) }.first { area in
                area.contains { self.has(self.profile.nameClass, at: $0) }
            }
            if let content = labelled {
                tile.name = try self.name(in: content, reader: &reader)
                if tile.name != nil, try self.hasOwnControl(in: content, reader: &reader) { controlled.append(tiles.count) }
            }
            tiles.append(tile)
        }
        let declared = tiles.indices.filter { tiles[$0].isOwn }
        let candidates = declared.isEmpty ? controlled : declared
        if candidates.count == 1 {
            tiles[candidates[0]].isOwn = true
        } else if candidates.count > 1 {
            for index in candidates {
                tiles[index].isOwn = false
                tiles[index].ambiguousSelf = true
            }
        }
        // A floating self view can also show the speaking animation. A two-person
        // layout alone is not evidence of speech, so keep the actual marker.
        if candidates.isEmpty, self.profile.otherTileClass != nil, tiles.count == 2, others.count == 1 {
            tiles[1 - others[0]].isOwn = true
        }
        return tiles
    }

    private func has(_ prefix: String, at index: Int) -> Bool {
        self.nodes[index].classes.contains { prefix.hasSuffix("_") ? $0.hasPrefix(prefix) : $0 == prefix }
    }

    private func owners(of members: [Int]) -> [Int: Int] {
        var counts: [Int: Int] = [:]
        for member in members {
            var current: Int? = member
            while let index = current {
                counts[index, default: 0] += 1
                current = self.nodes[index].parent
            }
        }
        return counts
    }

    private func areas(from member: Int, limit: Int, owned: [Int: Int]) -> [Int] {
        var result: [Int] = []
        var current: Int? = member
        while let index = current, result.count <= limit, owned[index] == 1, self.nodes[index].parent != nil {
            result.append(index)
            current = self.nodes[index].parent
        }
        return result
    }

    private func subtree(_ root: Int) -> [Int] {
        var result: [Int] = []
        var pending = [root]
        while let index = pending.popLast() {
            result.append(index)
            pending += self.children[index].reversed()
        }
        return result
    }

    private func name(in content: [Int], reader: inout Reader) throws -> String? {
        let labelled = content.filter { self.has(self.profile.nameClass, at: $0) }
        // The call can repeat the label inside a tile. Two different labels name nobody.
        let source = labelled.flatMap { self.subtree($0) }
        var found = Set<String>()
        for index in Set(source).sorted() where self.nodes[index].role == "AXStaticText" {
            let text = try reader.text(self.nodes[index].element, kAXValueAttribute as String) ?? ""
            let value = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if value.isEmpty { continue }
            guard MeetingCallSpeakerTimeline.validName(value) else { return nil }
            found.insert(value)
        }
        return found.count == 1 ? found.first : nil
    }

    private func hasOwnControl(in content: [Int], reader: inout Reader) throws -> Bool {
        guard !self.profile.ownTileControls.isEmpty else { return false }
        for index in content where self.nodes[index].role == "AXButton" {
            for attribute in [kAXDescriptionAttribute as String, kAXTitleAttribute as String] {
                if let label = try reader.text(self.nodes[index].element, attribute),
                   self.profile.ownTileControls.contains(label) { return true }
            }
        }
        return false
    }
}
#endif
