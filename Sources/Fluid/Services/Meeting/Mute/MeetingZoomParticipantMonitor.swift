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
    let isLocalUser: Bool
    let microphone: Microphone
}

nonisolated struct MeetingZoomParticipantRow: Equatable, Sendable {
    struct Detail: Equatable, Sendable {
        enum Field: String, Sendable {
            case title, description, value, help, roleDescription, children
        }

        let element: Int
        let role: String
        let field: Field
        let value: String
    }

    let participant: MeetingZoomParticipant
    var details: [Detail] = []
    var detailsComplete = true
    var frame: CGRect?
}

nonisolated enum MeetingZoomParticipantSurface: Equatable, Sendable {
    case absent
    case unavailable
    case read([MeetingZoomParticipantRow])

    var rows: [MeetingZoomParticipantRow] {
        if case let .read(rows) = self { return rows }
        return []
    }

    var logValue: String {
        switch self {
        case .absent: return "none"
        case .unavailable: return "failed"
        case let .read(rows): return String(rows.count)
        }
    }
}

nonisolated struct MeetingZoomParticipantReading: Equatable, Sendable {
    let tiles: MeetingZoomParticipantSurface
    let panel: MeetingZoomParticipantSurface
    var unrecognizedTiles = 0
}

nonisolated enum MeetingZoomParticipantLabels {
    private static let microphoneOn: Set<String> = ["computer audio unmuted", "звук компьютера включен"]
    private static let microphoneOff: Set<String> = [
        "computer audio muted", "звук компьютера выключен", "звук компьютера отключен",
    ]
    private static let videoStatuses: Set<String> = ["video off", "video on"]
    private static let localUserMarks: Set<String> = ["я", "me"]
    private static let roleMarks: Set<String> = [
        "организатор", "соорганизатор", "гость", "host", "co-host", "guest",
    ]
    private static let maximumNameLength = 200

    static func tile(_ label: String?) -> MeetingZoomParticipant? {
        guard let label, label.utf8.count <= 1024 else { return nil }
        var end = label.endIndex
        while let comma = label[..<end].lastIndex(of: ",") {
            if let microphone = self.microphone(String(label[label.index(after: comma)..<end])) {
                guard let name = self.validName(String(label[..<comma])) else { return nil }
                return MeetingZoomParticipant(name: name, isLocalUser: false, microphone: microphone)
            }
            end = comma
        }
        guard let comma = label.lastIndex(of: ","),
              self.videoStatuses.contains(self.normalized(String(label[label.index(after: comma)...]))),
              let name = self.validName(String(label[..<comma]))
        else { return nil }
        return MeetingZoomParticipant(name: name, isLocalUser: false, microphone: .unknown)
    }

    static func statusCodes(_ label: String?) -> [String] {
        guard let label, label.utf8.count <= 1024 else { return [] }
        let fields = label.components(separatedBy: ",")
        guard let microphone = fields.lastIndex(where: { self.microphone($0) != nil }) else { return [] }
        return fields[(microphone + 1)...].map(self.normalized).filter { !self.videoStatuses.contains($0) }
            .map { $0 == "active speaker" ? "active_speaker" : "other_status" }
    }

    static func panel(_ text: String?) -> MeetingZoomParticipant? {
        guard let text = self.validName(text ?? "") else { return nil }
        guard text.hasSuffix(")"), let open = text.lastIndex(of: "(") else {
            return MeetingZoomParticipant(name: text, isLocalUser: false, microphone: .unknown)
        }
        let marks = text[text.index(after: open)...].dropLast()
            .components(separatedBy: ",")
            .map(self.normalized)
        let isLocalUser = marks.contains { self.localUserMarks.contains($0) }
        guard isLocalUser || marks.allSatisfy({ self.roleMarks.contains($0) }) else {
            return MeetingZoomParticipant(name: text, isLocalUser: false, microphone: .unknown)
        }
        guard let name = self.validName(String(text[..<open])) else { return nil }
        return MeetingZoomParticipant(
            name: name,
            isLocalUser: isLocalUser,
            microphone: .unknown
        )
    }

    static func isParticipantList(_ label: String?) -> Bool {
        let label = self.normalized(label ?? "")
        return label.contains("участник") || label.contains("participant")
    }

    private static func microphone(_ value: String) -> MeetingZoomParticipant.Microphone? {
        let value = self.normalized(value)
        if self.microphoneOn.contains(value) { return .on }
        if self.microphoneOff.contains(value) { return .off }
        return nil
    }

    private static func validName(_ value: String) -> String? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name.count > self.maximumNameLength ? nil : name
    }

    private static func normalized(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
            .replacingOccurrences(of: "ё", with: "е")
    }
}

nonisolated enum MeetingZoomParticipantRoster {
    static func merged(tiles: [MeetingZoomParticipant], panel: [MeetingZoomParticipant]) -> [MeetingZoomParticipant] {
        var result = tiles
        let entries = Dictionary(grouping: panel, by: \.name)
        var handled = Set<String>()
        for entry in panel where handled.insert(entry.name).inserted {
            let matching = tiles.indices.filter { tiles[$0].name == entry.name }
            let listed = entries[entry.name]?.count ?? 0
            if matching.count == 1, listed == 1 {
                result[matching[0]] = MeetingZoomParticipant(
                    name: entry.name,
                    isLocalUser: entry.isLocalUser,
                    microphone: tiles[matching[0]].microphone
                )
            } else if matching.isEmpty {
                result += entries[entry.name] ?? []
            } else if listed > matching.count {
                let unmatched = MeetingZoomParticipant(name: entry.name, isLocalUser: false, microphone: .unknown)
                result += Array(repeating: unmatched, count: listed - matching.count)
            }
        }
        return result
    }
}

nonisolated protocol MeetingZoomParticipantReadingSource: Sendable {
    func read(window: AXUIElement) -> MeetingZoomParticipantReading
}

final nonisolated class MeetingZoomParticipantMonitor: @unchecked Sendable {
    typealias Logger = @Sendable (String) -> Void
    static let interval = 1.0
    static let maximumChangeLines = 200
    static let maximumSummaryLines = 300
    static let maximumSpeakerLines = 200

    private struct Target: @unchecked Sendable {
        let window: AXUIElement
    }

    private struct Identity: Hashable {
        let name: String
        let occurrence: Int
    }

    private struct DetailKey: Hashable {
        let surface: String
        let participant: Int
        let element: Int
        let field: MeetingZoomParticipantRow.Detail.Field
    }

    private let source: any MeetingZoomParticipantReadingSource
    private let logger: Logger
    private let rosters: MeetingZoomCallRosterStore
    private let capturer: any MeetingZoomWindowCapturing
    private let now: @Sendable () -> Date
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var tiles: [MeetingZoomParticipant] = []
    private var panel: [MeetingZoomParticipant] = []
    private var roster: MeetingZoomCallRoster?
    private var ownNameDetector = MeetingZoomOwnNameDetector()
    private var numbers: [Identity: Int] = [:]
    private var variants: [DetailKey: [String]] = [:]
    private var lastVariant: [DetailKey: Int] = [:]
    private var changeLines = 0
    private var summaryLines = 0
    private var lastSummary: String?
    private var lastRequest = -Double.infinity
    private var pending = false
    private var lastMoment: TimeInterval?
    private var outlinePeaks: [Int: MeetingZoomSpeakerFrame.Outline] = [:]
    private var lastSpeakerState: String?
    private var speakerLines = 0
    private var speakerSamples = 0
    private var capturedSamples = 0
    private var framedSamples = 0
    private var stopped = false

    init(
        source: any MeetingZoomParticipantReadingSource = MeetingZoomParticipantAXSource(),
        queue: DispatchQueue = DispatchQueue(label: "meeting.zoom.participants", qos: .utility),
        rosters: MeetingZoomCallRosterStore = .shared,
        capturer: any MeetingZoomWindowCapturing = MeetingZoomWindowCapturer(),
        now: @escaping @Sendable () -> Date = { Date() },
        logger: @escaping Logger = { DebugLogger.shared.info($0, source: "MeetingZoomParticipantMonitor") }
    ) {
        self.source = source
        self.queue = queue
        self.rosters = rosters
        self.capturer = capturer
        self.now = now
        self.logger = logger
    }

    var participants: [MeetingZoomParticipant] {
        self.lock.withLock { self.merged }
    }

    func request(
        window: AXUIElement,
        windowID: UInt32? = nil,
        windowFrame: CGRect? = nil,
        ownMicrophone: MeetingZoomParticipant.Microphone = .unknown,
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        let admitted = self.lock.withLock { () -> Bool in
            guard !self.stopped, !self.pending, uptime - self.lastRequest >= Self.interval else { return false }
            self.pending = true
            self.lastRequest = uptime
            return true
        }
        guard admitted else { return }
        let target = Target(window: window)
        self.queue.async {
            let reading = self.source.read(window: target.window)
            for line in self.accept(reading, ownMicrophone: ownMicrophone) {
                self.logger(line)
            }
            self.observeSpeaker(reading, windowID: windowID, windowFrame: windowFrame, at: uptime)
        }
    }

    private func observeSpeaker(
        _ reading: MeetingZoomParticipantReading,
        windowID: UInt32?,
        windowFrame: CGRect?,
        at time: TimeInterval
    ) {
        guard case let .read(rows) = reading.tiles, !rows.isEmpty else { return }
        let frames = rows.compactMap(\.frame)
        guard rows.count > 2, frames.count == rows.count, let windowID, let windowFrame else {
            self.record(reading, outlines: nil, at: time)
            return
        }
        self.capturer.capture(windowID: windowID, frame: windowFrame) { [weak self] image in
            self?.queue.async { [weak self] in
                let outlines = image.flatMap { MeetingZoomSpeakerFrame.outlines(in: $0, window: windowFrame, tiles: frames) }
                self?.record(reading, outlines: outlines, at: time)
            }
        }
    }

    private func record(
        _ reading: MeetingZoomParticipantReading,
        outlines: [MeetingZoomSpeakerFrame.Outline]?,
        at time: TimeInterval
    ) {
        let line = self.lock.withLock { () -> String? in
            guard !self.stopped, var roster = self.roster, time > self.lastMoment ?? -Double.infinity else { return nil }
            let previous = self.lastMoment
            self.lastMoment = time
            let people = reading.tiles.rows.map(\.participant)
            let names = people.map(\.name)
            let numbers = self.numbered(names)
            let framed = (outlines ?? []).indices.filter { outlines?[$0].isFramed == true }
            let speaker = framed.count == 1 && people[framed[0]].microphone != .off ? people[framed[0]].name : nil
            let microphones = self.openMicrophones(people, panel: reading.panel, known: roster.names)
            self.speakerSamples += 1
            if let outlines {
                self.capturedSamples += 1
                for (number, outline) in zip(numbers, outlines) where outline.share > self.outlinePeaks[number]?.share ?? 0 {
                    self.outlinePeaks[number] = outline
                }
            }
            if speaker != nil { self.framedSamples += 1 }
            roster.sharedNames.formUnion(Dictionary(grouping: names) { $0 }.filter { $0.value.count > 1 }.keys)
            if let previous, time - previous <= MeetingCallSpeakerTimeline.maximumSampleGap {
                if let last = roster.moments.indices.last, roster.moments[last].end == previous,
                   roster.moments[last].framed == speaker, roster.moments[last].openMicrophones == microphones {
                    roster.moments[last].end = time
                } else if roster.moments.count < MeetingZoomSpeakingMoment.maximumCount {
                    roster.moments.append(MeetingZoomSpeakingMoment(
                        start: previous,
                        end: time,
                        framed: speaker,
                        openMicrophones: microphones
                    ))
                }
            }
            self.roster = roster
            let marked = framed.map { "p\(numbers[$0])" }.joined(separator: ",")
            let state = "zoom_speaker framed=\(marked.isEmpty ? "none" : marked) image=\(outlines != nil) "
                + "open_microphones=\(microphones.map { String($0.count) } ?? "unknown")"
            guard people.count > 2, state != self.lastSpeakerState, self.speakerLines < Self.maximumSpeakerLines else { return nil }
            self.lastSpeakerState = state
            self.speakerLines += 1
            return state
        }
        if let line { self.logger(line) }
    }

    private func openMicrophones(
        _ people: [MeetingZoomParticipant],
        panel: MeetingZoomParticipantSurface,
        known: Set<String>
    ) -> Set<String>? {
        guard !people.contains(where: { $0.microphone == .unknown }) else { return nil }
        switch panel {
        case .unavailable: return nil
        case .absent: guard known.isSubset(of: Set(people.map(\.name))) else { return nil }
        case .read: guard self.merged.count == people.count else { return nil }
        }
        return Set(people.filter { $0.microphone == .on }.map(\.name))
    }

    private var speakerSummary: String? {
        guard self.speakerSamples > 0 else { return nil }
        let peaks = self.outlinePeaks.sorted { $0.key < $1.key }.prefix(12).map { number, outline in
            "p\(number)=\(Int(outline.share * 100))@\(outline.inset)"
        }
        return (["zoom_speaker_summary samples=\(self.speakerSamples) images=\(self.capturedSamples) framed=\(self.framedSamples)"] + peaks)
            .joined(separator: " ")
    }

    func stop() {
        let summary = self.lock.withLock { () -> String? in
            guard !self.stopped else { return nil }
            let summary = self.speakerSummary
            if var roster = self.roster, !roster.names.isEmpty {
                roster.endedAt = self.now()
                self.rosters.add(roster)
            }
            self.roster = nil
            self.ownNameDetector = MeetingZoomOwnNameDetector()
            self.stopped = true
            self.tiles = []
            self.panel = []
            self.numbers = [:]
            self.variants = [:]
            self.lastVariant = [:]
            self.lastSummary = nil
            return summary
        }
        if let summary { self.logger(summary) }
    }

    private var merged: [MeetingZoomParticipant] {
        MeetingZoomParticipantRoster.merged(tiles: self.tiles, panel: self.panel)
    }

    private func accept(
        _ reading: MeetingZoomParticipantReading,
        ownMicrophone: MeetingZoomParticipant.Microphone
    ) -> [String] {
        self.lock.withLock {
            self.pending = false
            guard !self.stopped else { return [] }
            if reading.tiles != .unavailable { self.tiles = reading.tiles.rows.map(\.participant) }
            if reading.panel != .unavailable { self.panel = reading.panel.rows.map(\.participant) }
            self.updateRoster(reading, ownMicrophone: ownMicrophone)
            var lines: [String] = []
            let summary = self.summary(reading)
            if summary != self.lastSummary, self.summaryLines < Self.maximumSummaryLines {
                self.summaryLines += 1
                self.lastSummary = summary
                lines.append(summary)
            }
            lines += self.changes(in: reading.tiles.rows, surface: "tile")
            lines += self.changes(in: reading.panel.rows, surface: "panel")
            return lines
        }
    }

    private func updateRoster(_ reading: MeetingZoomParticipantReading, ownMicrophone: MeetingZoomParticipant.Microphone) {
        let people = self.merged
        let date = self.now()
        var roster = self.roster ?? MeetingZoomCallRoster(startedAt: date, endedAt: date)
        roster.names.formUnion(people.map(\.name))
        roster.largestCount = max(roster.largestCount, people.count)
        roster.ownNames.formUnion(people.filter(\.isLocalUser).map(\.name))
        if reading.tiles != .unavailable,
           let name = self.ownNameDetector.observe(ownMicrophone: ownMicrophone, tiles: self.tiles) {
            roster.ownNames.insert(name)
        }
        self.roster = roster
    }

    private func numbered(_ names: [String]) -> [Int] {
        var occurrences: [String: Int] = [:]
        return names.map { name in
            let identity = Identity(name: name, occurrence: occurrences[name, default: 0])
            occurrences[name, default: 0] += 1
            if let number = self.numbers[identity] { return number }
            let number = self.numbers.count + 1
            self.numbers[identity] = number
            return number
        }
    }

    private func summary(_ reading: MeetingZoomParticipantReading) -> String {
        let current = self.merged
        let tiles = reading.tiles.rows
        let statuses = Dictionary(zip(self.numbered(tiles.map(\.participant.name)), tiles).map { number, row in
            (number, MeetingZoomParticipantLabels.statusCodes(row.details.first { $0.element == 0 && $0.field == .description }?.value))
        }) { first, _ in first }
        let people = zip(self.numbered(current.map(\.name)), current)
            .sorted { $0.0 < $1.0 }
            .map { number, participant -> String in
                var codes: [String] = participant.isLocalUser ? ["self"] : []
                codes.append(participant.microphone.rawValue)
                codes += statuses[number] ?? []
                return "p\(number)=" + codes.joined(separator: ",")
            }
        let counts = [
            "zoom_participants",
            "tiles=\(reading.tiles.logValue)",
            "panel=\(reading.panel.logValue)",
            "unrecognized_tiles=\(reading.unrecognizedTiles)",
            "details=\((reading.tiles.rows + reading.panel.rows).allSatisfy(\.detailsComplete) ? "complete" : "partial")",
        ]
        return (counts + people).joined(separator: " ")
    }

    private func changes(in rows: [MeetingZoomParticipantRow], surface: String) -> [String] {
        var lines: [String] = []
        for (number, row) in zip(self.numbered(rows.map(\.participant.name)), rows) {
            for detail in row.details {
                let key = DetailKey(surface: surface, participant: number, element: detail.element, field: detail.field)
                var known = self.variants[key] ?? []
                let variant: Int
                if let index = known.firstIndex(of: detail.value) {
                    variant = index + 1
                } else {
                    guard known.count < 32 else { continue }
                    known.append(detail.value)
                    self.variants[key] = known
                    variant = known.count
                }
                let previous = self.lastVariant.updateValue(variant, forKey: key)
                guard let previous, previous != variant, self.changeLines < Self.maximumChangeLines else { continue }
                self.changeLines += 1
                lines.append(
                    "zoom_participant_changed p\(number) surface=\(surface) element=\(detail.element) "
                        + "role=\(Self.loggableRole(detail.role)) field=\(detail.field.rawValue) variant=\(variant)"
                )
            }
        }
        return lines
    }

    private static func loggableRole(_ role: String) -> String {
        let standard: Set<String> = [
            "AXButton", "AXCell", "AXCheckBox", "AXGroup", "AXImage", "AXLevelIndicator", "AXMenuButton",
            "AXPopUpButton", "AXProgressIndicator", "AXRow", "AXStaticText", "AXTabGroup", "AXUnknown", "AXValueIndicator",
        ]
        return standard.contains(role) ? role : "other"
    }
}

nonisolated protocol MeetingZoomParticipantTreeReading {
    associatedtype Element
    mutating func visit() throws
    mutating func text(_ element: Element, _ attribute: String) throws -> String?
    mutating func children(_ element: Element) throws -> [Element]
    mutating func visibleRows(_ element: Element) throws -> [Element]
    mutating func frame(_ element: Element) throws -> CGRect?
}

extension MeetingMuteControlLocator.Reader: MeetingZoomParticipantTreeReading {
    mutating func text(_ element: AXUIElement, _ attribute: String) throws -> String? {
        MeetingCommunicationAXValue.string(try self.value(element, attribute))
    }

    mutating func visibleRows(_ element: AXUIElement) throws -> [AXUIElement] {
        try self.elements(element, kAXVisibleRowsAttribute as String)
    }
}

nonisolated struct MeetingZoomParticipantAXSource: MeetingZoomParticipantReadingSource {
    func read(window: AXUIElement) -> MeetingZoomParticipantReading {
        MeetingZoomParticipantTree(makeReader: { MeetingMuteControlLocator.Reader() }).read(window: window)
    }
}

nonisolated struct MeetingZoomParticipantTree<Reader: MeetingZoomParticipantTreeReading> {
    let makeReader: () -> Reader

    private struct Located {
        let element: Reader.Element
        let participant: MeetingZoomParticipant
    }

    private var leaves: Set<String> {
        [
            "AXButton", "AXCheckBox", "AXComboBox", "AXImage", "AXMenu", "AXMenuBar", "AXMenuButton", "AXPopUpButton",
            "AXSearchField", "AXSplitter", "AXStaticText", "AXTextArea", "AXTextField", "AXWebArea",
        ]
    }

    private var detailedRows: Int { 8 }
    private var detailedElements: Int { 12 }

    func read(window: Reader.Element) -> MeetingZoomParticipantReading {
        var reader = self.makeReader()
        var tiles: [Located] = []
        var lists: [Reader.Element] = []
        var unrecognized = 0
        do {
            var pending = [(window, 0)]
            while let (element, depth) = pending.popLast() {
                try reader.visit()
                let role = try reader.text(element, kAXRoleAttribute as String) ?? ""
                if self.leaves.contains(role) { continue }
                let label = try reader.text(element, kAXDescriptionAttribute as String)
                if role == "AXOutline" || role == "AXTable" {
                    let title = try reader.text(element, kAXTitleAttribute as String)
                    if MeetingZoomParticipantLabels.isParticipantList(label) || MeetingZoomParticipantLabels.isParticipantList(title) {
                        lists.append(element)
                    }
                    continue
                }
                if depth > 0, let participant = MeetingZoomParticipantLabels.tile(label) {
                    tiles.append(Located(element: element, participant: participant))
                    continue
                }
                if role == "AXTabGroup", label?.isEmpty == false { unrecognized += 1 }
                guard depth < 4 else { continue }
                pending += try reader.children(element).reversed().map { ($0, depth + 1) }
            }
        } catch {
            return MeetingZoomParticipantReading(tiles: .unavailable, panel: .unavailable)
        }
        return MeetingZoomParticipantReading(
            tiles: .read(self.rows(tiles, frames: self.frames(tiles))),
            panel: self.panel(lists),
            unrecognizedTiles: unrecognized
        )
    }

    private func panel(_ lists: [Reader.Element]) -> MeetingZoomParticipantSurface {
        guard let list = lists.first else { return .absent }
        guard lists.count == 1 else { return .unavailable }
        do {
            var reader = self.makeReader()
            var roots = try reader.visibleRows(list)
            if roots.isEmpty { roots = try reader.children(list) }
            var located: [Located] = []
            for root in roots {
                guard let participant = try self.panelParticipant(root, reader: &reader) else { continue }
                located.append(Located(element: root, participant: participant))
            }
            return .read(self.rows(located))
        } catch {
            return .unavailable
        }
    }

    private func panelParticipant(_ root: Reader.Element, reader: inout Reader) throws -> MeetingZoomParticipant? {
        var pending = [(root, 0)]
        var participant: MeetingZoomParticipant?
        var hasControl = false
        while let (element, depth) = pending.popLast(), participant == nil || !hasControl {
            try reader.visit()
            let role = try reader.text(element, kAXRoleAttribute as String) ?? ""
            if role == "AXStaticText", participant == nil {
                participant = MeetingZoomParticipantLabels.panel(try reader.text(element, kAXValueAttribute as String))
            }
            if ["AXButton", "AXMenuButton", "AXPopUpButton"].contains(role) { hasControl = true }
            guard depth < 3, !self.leaves.contains(role) else { continue }
            pending += try reader.children(element).reversed().map { ($0, depth + 1) }
        }
        return hasControl ? participant : nil
    }

    private func frames(_ located: [Located]) -> [CGRect?] {
        var reader = self.makeReader()
        return located.map { try? reader.frame($0.element) }
    }

    private func rows(_ located: [Located], frames: [CGRect?] = []) -> [MeetingZoomParticipantRow] {
        var reader = self.makeReader()
        return located.enumerated().map { index, item in
            var row = MeetingZoomParticipantRow(participant: item.participant)
            row.detailsComplete = false
            row.frame = frames.indices.contains(index) ? frames[index] : nil
            if index < self.detailedRows {
                var details: [MeetingZoomParticipantRow.Detail] = []
                row.detailsComplete = self.readDetails(of: item.element, into: &details, reader: &reader)
                row.details = details
            }
            return row
        }
    }

    private func readDetails(
        of root: Reader.Element,
        into result: inout [MeetingZoomParticipantRow.Detail],
        reader: inout Reader
    ) -> Bool {
        let fields: [(MeetingZoomParticipantRow.Detail.Field, String)] = [
            (.title, kAXTitleAttribute as String),
            (.description, kAXDescriptionAttribute as String),
            (.value, kAXValueAttribute as String),
            (.help, kAXHelpAttribute as String),
            (.roleDescription, kAXRoleDescriptionAttribute as String),
        ]
        var pending = [(root, 0)]
        var element = 0
        do {
            while let (node, depth) = pending.popLast() {
                guard element < self.detailedElements else { return false }
                try reader.visit()
                let role = try reader.text(node, kAXRoleAttribute as String) ?? ""
                for (field, attribute) in fields {
                    let value = try reader.text(node, attribute) ?? ""
                    result.append(.init(element: element, role: role, field: field, value: value))
                }
                let children = try reader.children(node)
                result.append(.init(element: element, role: role, field: .children, value: String(children.count)))
                element += 1
                if depth < 3 { pending += children.reversed().map { ($0, depth + 1) } }
            }
            return true
        } catch {
            return false
        }
    }
}
#endif
