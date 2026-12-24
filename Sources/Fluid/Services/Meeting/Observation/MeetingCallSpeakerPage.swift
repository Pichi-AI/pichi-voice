#if os(macOS)
import ApplicationServices
import Foundation

nonisolated struct MeetingCallSpeakerPageProfile: Equatable, Sendable {
    let nameClass: String
    var markerClass: String? = nil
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
    var isOnlyOther = false
    var classes: Set<String> = []
}

nonisolated struct MeetingCallSpeakerReading: Equatable, Sendable {
    enum Status: String, Sendable {
        case complete, partial
        case noDocument = "no_document"
        case unavailable
    }

    var status: Status
    var tiles: [MeetingCallSpeakerTile] = []
    var nodes = 0
    var depth = 0
    var styledNodes = 0
    var outline: [String] = []
    var styles: [String: Int] = [:]
    var showsUser = true
}

nonisolated enum MeetingCallPageStyle {
    static func isLoggable(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 40 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func outline(role: String, depth: Int, classes: [String]) -> String {
        let codes = ["AXGroup": "G", "AXStaticText": "T", "AXButton": "B", "AXImage": "I", "AXWebArea": "W", "AXHeading": "H"]
        return ([String(depth) + (codes[role] ?? "O")] + classes.filter(self.isLoggable).prefix(3)).joined(separator: ".")
    }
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
        let depth: Int
    }

    private static var skippedRoles: Set<String> {
        [
            "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXMenu", "AXMenuBar",
            "AXList", "AXTable", "AXOutline", "AXWebArea",
        ]
    }

    private static var maximumDepth: Int { 40 }
    private static var maximumMarkerClimb: Int { 3 }
    private static var maximumNameClimb: Int { 12 }
    private static var maximumNameLength: Int { 200 }

    let profile: MeetingCallSpeakerPageProfile
    private var nodes: [Node] = []
    private var children: [[Int]] = []

    init(profile: MeetingCallSpeakerPageProfile) { self.profile = profile }

    mutating func read(root: Reader.Element, reader: inout Reader) -> MeetingCallSpeakerReading {
        self.nodes = []
        self.children = []
        var depth = 0
        do {
            var pending: [(element: Reader.Element, parent: Int?, depth: Int)] = [(root, nil, 0)]
            while let item = pending.popLast() {
                try reader.visit()
                let role = try reader.text(item.element, kAXRoleAttribute as String) ?? ""
                if item.parent != nil, Self.skippedRoles.contains(role) { continue }
                let isLeaf = role == "AXStaticText" || role == "AXButton"
                let classes = isLeaf ? [] : try reader.classes(item.element)
                let index = self.nodes.count
                self.nodes.append(Node(element: item.element, parent: item.parent, role: role, classes: classes, depth: item.depth))
                self.children.append([])
                if let parent = item.parent { self.children[parent].append(index) }
                depth = max(depth, item.depth)
                guard !isLeaf, item.depth < Self.maximumDepth else { continue }
                for child in try reader.pageChildren(item.element).reversed() {
                    pending.append((element: child, parent: index, depth: item.depth + 1))
                }
            }
            let tiles: [MeetingCallSpeakerTile]
            if let markerClass = self.profile.markerClass {
                tiles = try self.markedTiles(markerClass, reader: &reader)
            } else {
                tiles = try self.namedTiles(reader: &reader)
            }
            var reading = MeetingCallSpeakerReading(status: .complete, tiles: tiles, nodes: self.nodes.count, depth: depth)
            reading.showsUser = self.profile.otherTileClass == nil
            reading.styledNodes = self.nodes.filter { !$0.classes.isEmpty }.count
            if self.profile.markerClass == nil {
                reading.outline = self.nodes.map { MeetingCallPageStyle.outline(role: $0.role, depth: $0.depth, classes: $0.classes) }
                let styles = self.nodes.flatMap(\.classes).filter(MeetingCallPageStyle.isLoggable)
                reading.styles = Dictionary(styles.map { ($0, 1) }, uniquingKeysWith: +)
            }
            return reading
        } catch {
            return MeetingCallSpeakerReading(status: .partial, nodes: self.nodes.count, depth: depth)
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
            if let content = labelled ?? (markers.count > 1 ? areas.last.map { self.subtree($0) } : nil) {
                tile.name = try self.name(in: content, reader: &reader)
                if tile.name != nil, try self.hasOwnControl(in: content, reader: &reader) { controlled.append(tiles.count) }
            }
            tiles.append(tile)
        }
        if !tiles.contains(where: \.isOwn), controlled.count == 1 { tiles[controlled[0]].isOwn = true }
        if tiles.filter(\.isOwn).count > 1 {
            for index in tiles.indices { tiles[index].isOwn = false }
        }
        if self.profile.otherTileClass != nil, tiles.count == 2, others.count == 1 {
            for index in tiles.indices {
                tiles[index].isSpeaking = false
                tiles[index].isOnlyOther = index == others[0]
                tiles[index].isOwn = index != others[0]
            }
        }
        return tiles
    }

    private func namedTiles(reader: inout Reader) throws -> [MeetingCallSpeakerTile] {
        let names = self.nodes.indices.filter { self.has(self.profile.nameClass, at: $0) }
        let owned = self.owners(of: names)
        var tiles: [MeetingCallSpeakerTile] = []
        for node in names {
            let area = self.areas(from: node, limit: Self.maximumNameClimb, owned: owned).last ?? node
            tiles.append(MeetingCallSpeakerTile(
                name: try self.name(in: self.subtree(node), reader: &reader),
                classes: Set(self.subtree(area).flatMap { self.nodes[$0].classes })
            ))
        }
        return tiles
    }

    private func has(_ prefix: String, at index: Int) -> Bool {
        self.nodes[index].classes.contains { $0.hasPrefix(prefix) }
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
        let source = labelled.isEmpty ? content : labelled.flatMap { self.subtree($0) }
        var found = Set<String>()
        for index in Set(source).sorted() where self.nodes[index].role == "AXStaticText" {
            let text = try reader.text(self.nodes[index].element, kAXValueAttribute as String) ?? ""
            let value = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !value.isEmpty, value.count <= Self.maximumNameLength { found.insert(value) }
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
