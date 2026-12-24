#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import PichiCallObservation

nonisolated struct MeetingCommunicationObservation: Sendable {
    let snapshot: CommunicationObservationSnapshot
    let evidence: CommunicationModuleEvidence
    let acquiredAtHostTime: UInt64
    var documentVersion: MeetingAXDocumentVersion? = nil
}

nonisolated protocol MeetingCommunicationObservationReading: Sendable {
    /// An unavailable read must not be counted as another app with zero active calls.
    func request(application: MeetingApplicationIdentity, boundWindowID: UInt32?, boundDocument: String?,
                 allowFocusedBrowserWindow: Bool, modules: MeetingCommunicationModuleSnapshot,
                 completion: @escaping @Sendable ([MeetingCommunicationObservation]?) -> Void)
    func ownsFocus(application: MeetingApplicationIdentity, windowID: UInt32, boundDocument: String?, documentVersion: MeetingAXDocumentVersion?) -> Bool
}

/// Native Teams and Slack wrap their entire web content in a scroll area. Prune history/list
/// and editable subtrees, not that outer viewport. Kept pure for recorded-hierarchy regression.
nonisolated enum MeetingCommunicationAXTraversal {
    static func descends(role: String, depth: Int, maximumDepth: Int = 12) -> Bool {
        depth < maximumDepth && !["AXTextField", "AXTextArea", "AXStaticText", "AXImage", "AXMenu", "AXMenuBar", "AXTabGroup", "AXList", "AXTable", "AXOutline"].contains(role)
    }
}

/// AX checkbox/switch values are numeric CF scalars, not NSString. Normalize the scalar at
/// the native boundary so descriptor expectedValue rules can consume actual 0/1/2 values.
nonisolated enum MeetingCommunicationAXValue {
    static func string(_ value: Any?) -> String? {
        let text: String?
        if let value = value as? String { text = value }
        else if let value = value as? NSNumber, value.doubleValue.isFinite { text = value.stringValue }
        else { text = (value as? URL)?.absoluteString }
        return text.flatMap { $0.utf8.count <= 1_024 ? $0 : nil }
    }
}

/// Shared, bounded native reader. Discovery scans once per second; active reads use only
/// validated cached call controls. Text inputs, chat text and participant names are not sampled.
final nonisolated class MeetingCommunicationAXProbe: MeetingCommunicationObservationReading, @unchecked Sendable {
    static let shared = MeetingCommunicationAXProbe()
    typealias Completion = @Sendable ([MeetingCommunicationObservation]?) -> Void
    private let queue = DispatchQueue(label: "meeting.communication.ax", qos: .utility)
    private let admissionLock = NSLock()
    private var admitted = 0
    private typealias Hierarchy = MeetingCommunicationAXHierarchy<AXUIElement>
    private struct CachedWindow {
        let window: AXUIElement
        let areaPath: [AXUIElement]?
        let surface: Hierarchy.Surface
    }
    private var cache: [String: CachedWindow] = [:]
    private var lastDiscovery: [String: Double] = [:]
    private var reportedFailures: Set<String> = []
    private var lastCallWindow: String?
    private var callWindowLines = 0

    func request(application: MeetingApplicationIdentity, boundWindowID: UInt32? = nil,
                 boundDocument: String? = nil, allowFocusedBrowserWindow: Bool = false, modules: MeetingCommunicationModuleSnapshot,
                 completion: @escaping Completion) {
        let accepted = self.admissionLock.withLock { () -> Bool in
            guard self.admitted < 2 else { return false }
            self.admitted += 1; return true
        }
        guard accepted else { completion(nil); return }
        self.queue.async {
            defer { self.admissionLock.withLock { self.admitted -= 1 } }
            completion(self.read(application: application, boundWindowID: boundWindowID,
                                 boundDocument: boundDocument, allowFocusedBrowserWindow: allowFocusedBrowserWindow, modules: modules))
        }
    }

    func invalidate() { self.queue.async { self.cache.removeAll(); self.lastDiscovery.removeAll() } }

    private func read(application: MeetingApplicationIdentity, boundWindowID: UInt32?, boundDocument: String?,
                      allowFocusedBrowserWindow: Bool, modules: MeetingCommunicationModuleSnapshot) -> [MeetingCommunicationObservation]? {
        guard AXIsProcessTrusted(), let pid = application.processID,
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == application.bundleIdentifier else { return nil }
        let candidates = modules.registry.candidates(bundleIdentifier: application.bundleIdentifier)
        guard !candidates.isEmpty else { return [] }
        let began = mach_absolute_time()
        let options: CGWindowListOption = boundWindowID == nil ? [.optionAll, .excludeDesktopElements] : .optionIncludingWindow
        guard let records = CGWindowListCopyWindowInfo(options, boundWindowID ?? kCGNullWindowID) as? [[String: Any]], records.count <= 4096 else { return nil }
        guard let descriptors = Self.windowDescriptors(records, application: application, processID: pid, boundWindowID: boundWindowID) else {
            self.reportFailure("window_count")
            return nil
        }
        let isRecording = boundWindowID != nil || allowFocusedBrowserWindow
        if descriptors.isEmpty {
            if isRecording { self.reportCallWindow("window_closed") }
            return []
        }
        do {
            var reader = MeetingMuteControlLocator.Reader()
            let app = AXUIElementCreateApplication(pid)
            _ = try reader.value(app, kAXRoleAttribute as String)
            let browser = candidates.contains { $0.descriptor.matchesBrowserBundleIdentifier(application.bundleIdentifier) }
            let listed = try reader.elements(app, kAXWindowsAttribute as String)
            let windows = try Self.observationWindows(listed, allowFocused: browser && allowFocusedBrowserWindow) {
                guard let value = try reader.value(app, kAXFocusedWindowAttribute as String),
                      CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
                // swiftlint:disable:next force_cast - CF type ID verified above.
                return (value as! AXUIElement)
            }
            guard windows.count <= 16 else { self.reportFailure("ax_window_count"); return nil }
            var results: [MeetingCommunicationObservation] = []
            var skipped = Set<String>()
            for window in windows {
                guard let frame = try reader.frame(window),
                      let descriptor = MeetingMuteControlLocator.matchingWindow(processID: pid, frame: frame,
                        title: try reader.string(window, kAXTitleAttribute as String), windows: descriptors) else { skipped.insert("window_unmatched"); continue }
                let key = "\(pid):\(descriptor.windowID)"
                var cached = self.cache[key]
                if ProcessInfo.processInfo.systemUptime - (self.lastDiscovery[key] ?? -.infinity) >= 1 { cached = nil; self.cache[key] = nil }
                if let current = cached {
                    let controlsValid = try current.surface.controls.allSatisfy { try reader.validate($0.path) }
                    let areaValid = try current.areaPath.map { try reader.validate($0) } ?? true
                    if !CFEqual(current.window, window) || !controlsValid || !areaValid { cached = nil; self.cache[key] = nil }
                }
                if cached == nil {
                    let now = ProcessInfo.processInfo.systemUptime
                    guard now - (self.lastDiscovery[key] ?? -.infinity) >= 1 else { skipped.insert("retry"); continue }
                    if self.lastDiscovery.count >= 64, self.lastDiscovery[key] == nil, let oldest = self.lastDiscovery.min(by: { $0.value < $1.value })?.key { self.lastDiscovery[oldest] = nil; self.cache[oldest] = nil }
                    self.lastDiscovery[key] = now
                    var areaPath: [AXUIElement]?, browserURL: String?
                    if browser {
                        guard let path = try Hierarchy.outerDocument(in: window, reader: &reader), let area = path.last else {
                            skipped.insert("no_single_page")
                            continue
                        }
                        guard let rawURL = try reader.documentURL(area), let document = Self.documentIdentity(rawURL),
                              boundDocument == nil || boundDocument == document,
                              candidates.contains(where: { $0.matches(bundleIdentifier: application.bundleIdentifier, documentURL: document) }) else {
                            skipped.insert("other_page")
                            continue
                        }
                        areaPath = path
                        browserURL = rawURL
                    }
                    let matching = candidates.filter { $0.matches(bundleIdentifier: application.bundleIdentifier, documentURL: browserURL) }
                    let selectors = matching.flatMap { $0.descriptor.selectors }
                    let registrations = matching.compactMap { modules.registration(id: $0.descriptor.id) }
                    let depth = registrations.map(\.browserControlDepth).max() ?? 16
                    let connected = matching.flatMap { $0.descriptor.callRules.connected }
                    var callControls: [Hierarchy.Control] = [], otherControls: [Hierarchy.Control] = []
                    var surface = try Hierarchy.surface(prefix: areaPath ?? [window], browserURL: browserURL, browserDepth: depth, reader: &reader) { item, reader in
                        guard let element = item.path.last else { return false }
                        let value = try self.control(element, ancestors: item.ancestors, reader: &reader)
                        guard selectors.contains(where: { $0.matches(value) }) else { return false }
                        if connected.contains(where: { $0.matches(value) }) { callControls.append(item) } else { otherControls.append(item) }
                        return true
                    }
                    if registrations.contains(where: \.readsControlsNearLeaveButton), callControls.count == 1 {
                        surface = surface?.keeping(callControls + Hierarchy.closest(to: callControls[0], among: otherControls))
                    }
                    guard let surface else { self.reportFailure("controls"); return nil }
                    cached = CachedWindow(window: window, areaPath: areaPath, surface: surface)
                    if self.cache.count >= 32, let oldest = self.cache.keys.first { self.cache[oldest] = nil; self.lastDiscovery[oldest] = nil }
                    if !surface.controls.isEmpty { self.cache[key] = cached }
                }
                guard let current = cached else { continue }
                let document = current.surface.document
                guard boundDocument == nil || boundDocument == document else { self.cache[key] = nil; continue }
                let controls = try current.surface.controls.compactMap { item -> CommunicationControlSnapshot? in
                    guard let element = item.path.last else { return nil }
                    return try self.control(element, ancestors: item.ancestors, reader: &reader)
                }
                let snapshot = CommunicationObservationSnapshot(bundleIdentifier: application.bundleIdentifier, processID: pid,
                    windowID: descriptor.windowID, documentURL: document,
                    windowIdentifier: try reader.string(window, kAXIdentifierAttribute as String), windowTitle: descriptor.title, controls: controls)
                guard try current.surface.stillOwnsFrames(reader: &reader) else { self.cache[key] = nil; continue }
                if let evidence = modules.resolve(snapshot) {
                    results.append(.init(snapshot: snapshot, evidence: evidence, acquiredAtHostTime: began, documentVersion: current.surface.documentVersion))
                }
            }
            if isRecording, !skipped.contains("retry") {
                let inCall = results.contains { $0.evidence.callState == .inCall }
                let reasons = skipped.union(results.isEmpty ? [] : ["no_call_controls"]).sorted().joined(separator: ",")
                self.reportCallWindow(inCall ? "visible" : reasons.isEmpty ? "not_listed" : reasons, windows: windows.count, listed: listed.count)
            }
            return results
        } catch {
            self.reportFailure("read_\(error)")
            return nil
        }
    }

    static func windowDescriptors(_ records: [[String: Any]], application: MeetingApplicationIdentity, processID: Int32,
                                  boundWindowID: UInt32?) -> [MeetingMuteControlLocator.WindowDescriptor]? {
        let descriptors = records.compactMap { row -> MeetingMuteControlLocator.WindowDescriptor? in
            guard (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == processID,
                  (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let id = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  boundWindowID == nil || boundWindowID == id,
                  let value = row[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: value as CFDictionary) else { return nil }
            return .init(windowID: id, processID: processID, bundleIdentifier: application.bundleIdentifier,
                         frame: frame, title: row[kCGWindowName as String] as? String)
        }
        return descriptors.count <= 512 ? descriptors : nil
    }

    private func reportCallWindow(_ code: String, windows: Int = 0, listed: Int = 0) {
        let line = "call_window=\(code) windows=\(windows) listed=\(listed)"
        guard line != self.lastCallWindow, self.callWindowLines < 300 else { return }
        self.lastCallWindow = line
        self.callWindowLines += 1
        DebugLogger.shared.info("Meeting mute_observation \(line)", source: "MeetingCommunicationAXProbe")
    }

    private func reportFailure(_ code: String) {
        guard self.reportedFailures.count < 16, self.reportedFailures.insert(code).inserted else { return }
        DebugLogger.shared.info("Meeting mute_observation probe_failure=\(code)", source: "MeetingCommunicationAXProbe")
    }

    /// A full-screen browser can expose its focused window while AXWindows is empty.
    /// Only selected-browser or already bound microphone observations opt into this fallback.
    static func observationWindows<Element>(_ listed: [Element], allowFocused: Bool,
                                             focused: () throws -> Element?) rethrows -> [Element] {
        guard listed.isEmpty, allowFocused, let window = try focused() else { return listed }
        return [window]
    }

    private func control(_ element: AXUIElement, ancestors: [String], reader: inout MeetingMuteControlLocator.Reader) throws -> CommunicationControlSnapshot {
        let labels = try [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute]
            .compactMap { try reader.string(element, $0 as String) }.filter { $0.utf8.count <= 1024 }
        return .init(role: try reader.string(element, kAXRoleAttribute as String) ?? "",
            identifier: try reader.string(element, kAXIdentifierAttribute as String), labels: labels,
            value: MeetingCommunicationAXValue.string(try reader.value(element, kAXValueAttribute as String)), ancestorIdentifiers: ancestors)
    }

    static func documentIdentity(_ value: String) -> String? {
        guard value.utf8.count <= 4096, var url = URLComponents(string: value),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil, url.user == nil, url.password == nil else { return nil }
        url.query = nil; url.fragment = nil; url.host = url.host?.lowercased()
        return url.string
    }

    func ownsFocus(application: MeetingApplicationIdentity, windowID: UInt32, boundDocument: String?, documentVersion: MeetingAXDocumentVersion?) -> Bool {
        guard let pid = application.processID, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == application.bundleIdentifier else { return false }
        do {
            var reader = MeetingMuteControlLocator.Reader()
            let app = AXUIElementCreateApplication(pid)
            guard let value = try reader.value(app, kAXFocusedWindowAttribute as String),
                  CFGetTypeID(value) == AXUIElementGetTypeID(),
                  let owned = self.queue.sync(execute: { self.cache["\(pid):\(windowID)"] }),
                  CFEqual(value, owned.window) else { return false }
            // A tab switch can keep the same focused window. Validate the pinned web area
            // before retaining a temporary grant or attributing another key-down to this call.
            if let boundDocument {
                guard owned.surface.document == boundDocument, documentVersion == nil || owned.surface.documentVersion == documentVersion,
                      let path = owned.areaPath,
                      try reader.validate(path), try owned.surface.stillOwnsFrames(reader: &reader),
                      try owned.surface.controls.allSatisfy({ try reader.validate($0.path) }) else { return false }
            }
            return true
        } catch { return false }
    }
}
#endif
