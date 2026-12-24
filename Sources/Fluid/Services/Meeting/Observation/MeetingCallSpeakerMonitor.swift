#if os(macOS)
import ApplicationServices
import Foundation
import PichiCallObservation

nonisolated struct MeetingCallSpeakerTarget: Sendable {
    let application: MeetingApplicationIdentity
    let document: String?
    let modules: MeetingCommunicationModuleSnapshot
}

nonisolated protocol MeetingCallSpeakerObserving: AnyObject, Sendable {
    func request(_ target: MeetingCallSpeakerTarget)
    func stop()
}

nonisolated protocol MeetingCallSpeakerReadingSource: Sendable {
    func read(_ target: MeetingCallSpeakerTarget) -> (moduleID: String, reading: MeetingCallSpeakerReading)?
}

final nonisolated class MeetingCallSpeakerMonitor: MeetingCallSpeakerObserving, @unchecked Sendable {
    typealias Logger = @Sendable (String) -> Void
    static let interval = 0.5
    static let maximumInterval = 1.5
    static let maximumLines = 300
    static let maximumOutlines = 3
    static let outlineNodesPerLine = 16

    private let source: any MeetingCallSpeakerReadingSource
    private let timelines: MeetingCallSpeakerTimelineStore
    private let queue: DispatchQueue
    private let clock: @Sendable () -> TimeInterval
    private let logger: Logger
    private let lock = NSLock()
    private var timeline: MeetingCallSpeakerTimeline?
    private var numbers: [String: Int] = [:]
    private var classes: [Int: Set<String>] = [:]
    private var lastSummary: String?
    private var styles: [String: Int]?
    private var outlinedNodes: Int?
    private var outlines = 0
    private var lines = 0
    private var reads = 0
    private var incompleteReads = 0
    private var speakingReads = 0
    private var moduleID: String?
    private var nextRequest = -Double.infinity
    private var pending = false
    private var stopped = false

    init(
        source: any MeetingCallSpeakerReadingSource = MeetingCallSpeakerAXSource(),
        timelines: MeetingCallSpeakerTimelineStore = .shared,
        queue: DispatchQueue = DispatchQueue(label: "meeting.call.speakers", qos: .utility),
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        logger: @escaping Logger = { DebugLogger.shared.info($0, source: "MeetingCallSpeakerMonitor") }
    ) {
        self.source = source
        self.timelines = timelines
        self.queue = queue
        self.clock = clock
        self.logger = logger
    }

    func request(_ target: MeetingCallSpeakerTarget) {
        let admitted = self.lock.withLock { () -> Bool in
            guard !self.stopped, !self.pending, self.clock() >= self.nextRequest else { return false }
            self.pending = true
            return true
        }
        guard admitted else { return }
        self.queue.async {
            let began = self.clock()
            let result = self.source.read(target)
            for line in self.accept(result, began: began, ended: self.clock()) {
                self.logger(line)
            }
        }
    }

    func stop() {
        let summary = self.lock.withLock { () -> String? in
            guard !self.stopped else { return nil }
            self.stopped = true
            let timeline = self.timeline
            self.timeline = nil
            self.numbers = [:]
            self.classes = [:]
            self.styles = nil
            guard let moduleID = self.moduleID else { return nil }
            if let timeline { self.timelines.add(timeline) }
            return "call_page_summary module=\(moduleID) reads=\(self.reads) incomplete=\(self.incompleteReads) "
                + "speaking=\(self.speakingReads) turns=\(timeline?.turns.count ?? 0) own=\(timeline?.ownNames.isEmpty == false)"
                + (timeline?.pairTurns.isEmpty == false ? " call_of_two=true" : "")
        }
        if let summary { self.logger(summary) }
    }

    private func accept(
        _ result: (moduleID: String, reading: MeetingCallSpeakerReading)?,
        began: TimeInterval,
        ended: TimeInterval
    ) -> [String] {
        self.lock.withLock {
            self.pending = false
            self.nextRequest = began + min(Self.maximumInterval, max(Self.interval, (ended - began) * 4))
            guard !self.stopped, let result else { return [] }
            let reading = result.reading
            self.moduleID = result.moduleID
            self.reads += 1
            if reading.status == .complete {
                var timeline = self.timeline ?? MeetingCallSpeakerTimeline(startedAt: began, showsUser: reading.showsUser)
                timeline.add(reading.tiles, at: began)
                self.timeline = timeline
                if reading.tiles.contains(where: \.isSpeaking) { self.speakingReads += 1 }
            } else {
                self.incompleteReads += 1
            }
            var output: [String] = []
            let state = "call_page module=\(result.moduleID) read=\(reading.status.rawValue) tiles=\(reading.tiles.count) "
                + "named=\(reading.tiles.filter { $0.name != nil }.count) own=\(reading.tiles.contains(where: \.isOwn))"
            if state != self.lastSummary {
                self.lastSummary = state
                output.append("\(state) nodes=\(reading.nodes) depth=\(reading.depth) styled=\(reading.styledNodes) ms=\(Int((ended - began) * 1000))")
            }
            if reading.status == .complete {
                output += self.classChanges(reading.tiles)
                if reading.tiles.isEmpty { output += self.styleChanges(reading.styles) }
            }
            output = Array(output.prefix(max(0, Self.maximumLines - self.lines)))
            self.lines += output.count
            return output + self.outline(reading.outline)
        }
    }

    private func outline(_ nodes: [String]) -> [String] {
        guard !nodes.isEmpty, self.outlines < Self.maximumOutlines,
              abs(nodes.count - (self.outlinedNodes ?? -100)) >= 15 else { return [] }
        self.outlinedNodes = nodes.count
        self.outlines += 1
        return stride(from: 0, to: nodes.count, by: Self.outlineNodesPerLine).map { start in
            let part = nodes[start..<min(start + Self.outlineNodesPerLine, nodes.count)]
            return "call_page_tree \(self.outlines) from=\(start) " + part.joined(separator: " ")
        }
    }

    private func styleChanges(_ styles: [String: Int]) -> [String] {
        defer { self.styles = styles }
        guard let previous = self.styles, previous != styles else { return [] }
        let added = styles.filter { $0.value > previous[$0.key, default: 0] }.keys.sorted().prefix(8).map { "+\($0)" }
        let removed = previous.filter { $0.value > styles[$0.key, default: 0] }.keys.sorted().prefix(8).map { "-\($0)" }
        return ["call_page_style " + (added + removed).joined(separator: " ")]
    }

    private func classChanges(_ tiles: [MeetingCallSpeakerTile]) -> [String] {
        var output: [String] = []
        for tile in tiles {
            guard let name = tile.name, !tile.classes.isEmpty else { continue }
            let number = self.numbers[name] ?? self.numbers.count + 1
            self.numbers[name] = number
            guard let previous = self.classes.updateValue(tile.classes, forKey: number), previous != tile.classes else { continue }
            let added = tile.classes.subtracting(previous).filter(MeetingCallPageStyle.isLoggable).sorted().prefix(6).map { "+\($0)" }
            let removed = previous.subtracting(tile.classes).filter(MeetingCallPageStyle.isLoggable).sorted().prefix(6).map { "-\($0)" }
            guard !added.isEmpty || !removed.isEmpty else { continue }
            output.append("call_page_class p\(number) " + (added + removed).joined(separator: " "))
        }
        return output
    }
}

nonisolated struct MeetingCallSpeakerAXSource: MeetingCallSpeakerReadingSource {
    private typealias Hierarchy = MeetingCommunicationAXHierarchy<AXUIElement>

    func read(_ target: MeetingCallSpeakerTarget) -> (moduleID: String, reading: MeetingCallSpeakerReading)? {
        let bundle = target.application.bundleIdentifier
        let registrations = target.modules.registrations.filter {
            $0.speakerPage != nil && $0.module.descriptor.matchesBrowserBundleIdentifier(bundle)
        }
        guard !registrations.isEmpty, AXIsProcessTrusted(), let processID = target.application.processID else { return nil }
        let app = AXUIElementCreateApplication(processID)
        var found: [(registration: MeetingCommunicationModuleRegistration, area: AXUIElement)] = []
        do {
            var reader = MeetingMuteControlLocator.Reader()
            _ = try reader.value(app, kAXRoleAttribute as String)
            let listed = try reader.elements(app, kAXWindowsAttribute as String)
            let windows = try MeetingCommunicationAXProbe.observationWindows(listed, allowFocused: true) {
                guard let value = try reader.value(app, kAXFocusedWindowAttribute as String),
                      CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
                // swiftlint:disable:next force_cast
                return (value as! AXUIElement)
            }
            for window in windows.prefix(16) {
                guard let area = try Hierarchy.outerDocument(in: window, reader: &reader)?.last,
                      let url = try reader.documentURL(area),
                      let document = MeetingCommunicationAXProbe.documentIdentity(url),
                      target.document == nil || target.document == document,
                      let registration = registrations.first(where: { $0.module.matches(bundleIdentifier: bundle, documentURL: document) })
                else { continue }
                found.append((registration, area))
            }
        } catch {
            return nil
        }
        guard found.count == 1, let call = found.first, let profile = call.registration.speakerPage else { return nil }
        var reader = MeetingMuteControlLocator.Reader()
        reader.nodesRemaining = 1500
        reader.attributesRemaining = 5000
        reader.deadline = ContinuousClock.now.advanced(by: .milliseconds(250))
        var page = MeetingCallSpeakerPage<MeetingMuteControlLocator.Reader>(profile: profile)
        return (call.registration.module.descriptor.id, page.read(root: call.area, reader: &reader))
    }
}
#endif
