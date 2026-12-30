#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics
import CoreMedia
import Foundation
import PichiCallObservation

/// Chrome can briefly drop AXFocusedWindow while switching Spaces. Use the
/// window of its focused control, or an explicitly focused main window.
/// A main window, a frontmost PID or a single listed window alone is not proof.
nonisolated enum MeetingWindowFocus {
    static func fallback<Window: Equatable>(
        foreground: Bool,
        controlWindow: Window?,
        mainWindow: Window?,
        mainHasFocus: Bool,
        owns: (Window) -> Bool
    ) -> Window? {
        guard foreground else { return nil }
        if let controlWindow {
            guard owns(controlWindow), mainWindow == nil || mainWindow == controlWindow else { return nil }
            return controlWindow
        }
        guard mainHasFocus, let mainWindow, owns(mainWindow) else { return nil }
        return mainWindow
    }

    static func owned(_ value: CFTypeRef?, pid: pid_t) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast - CF type checked above
        let element = value as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid else { return nil }
        return element
    }

    static func recover(
        app: AXUIElement,
        pid: pid_t,
        reader: inout MeetingMuteControlLocator.Reader
    ) throws -> AXUIElement? {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        func element(_ node: AXUIElement, _ attribute: String, _ reader: inout MeetingMuteControlLocator.Reader) throws -> AXUIElement? {
            guard let raw = try reader.value(node, attribute) else { return nil }
            guard let element = owned(raw, pid: pid) else { throw FocusError.foreignElement }
            return element
        }
        let main = try element(app, kAXMainWindowAttribute as String, &reader)
        // Reader sets a per-element messaging timeout. Never pass a system-wide
        // element here: doing so would change the timeout of every AX client in Pichi.
        let child = try element(app, kAXFocusedUIElementAttribute as String, &reader)
        var window: AXUIElement?
        if let child {
            window = try element(child, kAXWindowAttribute as String, &reader)
            if window == nil, try reader.role(child) == "AXWindow" { window = child }
            guard window != nil else { return nil }
        }
        var mainHasFocus = false
        if window == nil, let main { mainHasFocus = try reader.value(main, kAXFocusedAttribute as String) as? Bool == true }
        guard let selected = fallback(
            foreground: NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
            controlWindow: window, mainWindow: main, mainHasFocus: mainHasFocus, owns: { owned($0, pid: pid) != nil }
        ), try reader.role(selected) == "AXWindow",
           try reader.string(selected, kAXSubroleAttribute as String) == "AXStandardWindow",
           try reader.value(selected, kAXModalAttribute as String) as? Bool != true,
           try reader.value(selected, kAXMinimizedAttribute as String) as? Bool != true else { return nil }
        return selected
    }

    enum FocusError: Error { case foreignElement }
}

nonisolated struct MeetingCommunicationObservation: Sendable {
    let snapshot: CommunicationObservationSnapshot
    let evidence: CommunicationModuleEvidence
    let acquiredAtHostTime: UInt64
    var documentVersion: MeetingAXDocumentVersion? = nil
    /// An already bound window may veto capture even if it cannot establish a new pairing.
    var muteOnly = false
}

nonisolated protocol MeetingCommunicationObservationReading: Sendable {
    func requestCallWindows(application: MeetingApplicationIdentity, modules: MeetingCommunicationModuleSnapshot,
                            completion: @escaping @Sendable ([MeetingCommunicationObservation]?) -> Void)
    /// An unavailable read must not be counted as another app with zero active calls.
    func request(application: MeetingApplicationIdentity, boundWindowID: UInt32?, boundDocument: String?,
                 allowFocusedBrowserWindow: Bool, modules: MeetingCommunicationModuleSnapshot,
                 completion: @escaping @Sendable ([MeetingCommunicationObservation]?) -> Void)
    func ownsFocus(application: MeetingApplicationIdentity, windowID: UInt32, boundDocument: String?, documentVersion: MeetingAXDocumentVersion?) -> Bool
    func readPage(_ page: MeetingCallPage, now: @escaping @Sendable () -> CMTime, completion: @escaping @Sendable (MeetingCallPageCheck) -> Void)
    func readWindows(of call: MeetingCallPage, _ signs: MeetingBrowserSharingSigns, completion: @escaping @Sendable (MeetingBrowserWindows?) -> Void)
}

extension MeetingCommunicationObservationReading {
    func requestCallWindows(application: MeetingApplicationIdentity, modules: MeetingCommunicationModuleSnapshot,
                            completion: @escaping @Sendable ([MeetingCommunicationObservation]?) -> Void) {
        completion(nil)
    }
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

/// Shared, bounded native reader. A selected meeting document can replace its
/// lobby controls without navigation. Its short rediscovery window runs only
/// when requested, never on a new background timer.
final nonisolated class MeetingCommunicationAXProbe: MeetingCommunicationObservationReading, @unchecked Sendable {
    static let shared = MeetingCommunicationAXProbe()
    typealias Completion = @Sendable ([MeetingCommunicationObservation]?) -> Void
    /// The reader of call video. It tells a single window of an app from the other windows of the app, not only finds it by its frame,
    /// and uses the rules for video where a service has them.
    let comparesAllWindows: Bool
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
    private let pages = MeetingCallPageReader()

    init(comparesAllWindows: Bool = false) { self.comparesAllWindows = comparesAllWindows }

    func request(application: MeetingApplicationIdentity, boundWindowID: UInt32? = nil,
                 boundDocument: String? = nil, allowFocusedBrowserWindow: Bool = false, modules: MeetingCommunicationModuleSnapshot,
                 completion: @escaping Completion) {
        enqueue(application: application, boundWindowID: boundWindowID, boundDocument: boundDocument,
                allowFocusedBrowserWindow: allowFocusedBrowserWindow, modules: modules, otherWindows: false, completion: completion)
    }

    func requestCallWindows(application: MeetingApplicationIdentity, modules: MeetingCommunicationModuleSnapshot,
                            completion: @escaping Completion) {
        enqueue(application: application, boundWindowID: nil, boundDocument: nil, allowFocusedBrowserWindow: false,
                modules: modules, otherWindows: true, completion: completion)
    }

    private func enqueue(application: MeetingApplicationIdentity, boundWindowID: UInt32?,
                         boundDocument: String?, allowFocusedBrowserWindow: Bool, modules: MeetingCommunicationModuleSnapshot,
                         otherWindows: Bool, completion: @escaping Completion) {
        let accepted = self.admissionLock.withLock { () -> Bool in
            guard self.admitted < 2 else { return false }
            self.admitted += 1; return true
        }
        guard accepted else { completion(nil); return }
        self.queue.async {
            defer { self.admissionLock.withLock { self.admitted -= 1 } }
            completion(self.read(application: application, boundWindowID: boundWindowID,
                                 boundDocument: boundDocument, allowFocusedBrowserWindow: allowFocusedBrowserWindow,
                                 modules: modules, otherWindows: otherWindows))
        }
    }

    func invalidate() {
        self.queue.async { self.cache.removeAll(); self.lastDiscovery.removeAll() }
        self.pages.invalidate()
    }

    func readPage(_ page: MeetingCallPage, now: @escaping @Sendable () -> CMTime, completion: @escaping @Sendable (MeetingCallPageCheck) -> Void) {
        self.pages.read(page, now: now, find: { self.elements(of: page) }, completion: completion)
    }

    func readWindows(of call: MeetingCallPage, _ signs: MeetingBrowserSharingSigns, completion: @escaping @Sendable (MeetingBrowserWindows?) -> Void) {
        self.pages.readWindows(of: call, signs, completion: completion)
    }

    func window(of page: MeetingCallPage) -> AXUIElement? { self.pages.window(of: page) { self.elements(of: page) } }

    private func elements(of page: MeetingCallPage) -> MeetingCallPageReader.Elements? {
        guard let found = self.queue.sync(execute: { self.cache["\(page.window.processID):\(page.window.windowID)"] }),
              let path = found.areaPath else { return nil }
        return (path, found.surface)
    }

    private func read(application: MeetingApplicationIdentity, boundWindowID: UInt32?, boundDocument: String?,
                      allowFocusedBrowserWindow: Bool, modules: MeetingCommunicationModuleSnapshot,
                      otherWindows: Bool) -> [MeetingCommunicationObservation]? {
        guard AXIsProcessTrusted(), let pid = application.processID,
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == application.bundleIdentifier else { return nil }
        let modules = self.comparesAllWindows ? modules.forCallVideo : modules
        let candidates = modules.registry.candidates(bundleIdentifier: application.bundleIdentifier)
        guard !candidates.isEmpty else { return [] }
        let began = mach_absolute_time()
        let compared = self.comparesAllWindows && !candidates.contains { $0.descriptor.matchesBrowserBundleIdentifier(application.bundleIdentifier) }
            ? boundWindowID : nil
        let listedWindowID = compared == nil ? boundWindowID : nil
        let options: CGWindowListOption = listedWindowID == nil ? [.optionAll, .excludeDesktopElements] : .optionIncludingWindow
        guard let records = CGWindowListCopyWindowInfo(options, listedWindowID ?? kCGNullWindowID) as? [[String: Any]], records.count <= 4096 else { return nil }
        guard let descriptors = Self.windowDescriptors(records, application: application, processID: pid, boundWindowID: listedWindowID) else { return nil }
        if descriptors.isEmpty { return [] }
        do {
            var reader = MeetingMuteControlLocator.Reader()
            let app = AXUIElementCreateApplication(pid)
            _ = try reader.value(app, kAXRoleAttribute as String)
            let browser = candidates.contains { $0.descriptor.matchesBrowserBundleIdentifier(application.bundleIdentifier) }
            let (nativeDepth, readsNativeDOMIdentifiers) = Self.nativeReading(bundleIdentifier: application.bundleIdentifier, modules: modules)
            func readsDOMIdentifiers(at document: String?) -> Bool {
                readsNativeDOMIdentifiers || self.comparesAllWindows
                    && Self.readsPageIdentifiers(bundleIdentifier: application.bundleIdentifier, document: document, modules: modules)
            }
            let listed = try reader.elements(app, kAXWindowsAttribute as String)
            let pinnedTab = browser && allowFocusedBrowserWindow && boundDocument != nil && boundWindowID == nil
            func focused(_ reader: inout MeetingMuteControlLocator.Reader) throws -> AXUIElement? {
                if let value = try reader.value(app, kAXFocusedWindowAttribute as String) {
                    return MeetingWindowFocus.owned(value, pid: pid)
                }
                guard browser, allowFocusedBrowserWindow else { return nil }
                return try MeetingWindowFocus.recover(app: app, pid: pid, reader: &reader)
            }
            let initial = try Self.observationWindows(
                listed, allowFocused: browser && allowFocusedBrowserWindow, requireFocused: pinnedTab
            ) { try focused(&reader) }
            // AXWindows can temporarily drop a covered window. A saved element
            // is only a lookup hint: its process, CG identity, document, frame
            // and controls must all survive a new read. Never reuse mute state.
            var windows = initial
            var retained: [(AXUIElement, UInt32, MeetingAXDocumentVersion)] = []
            if browser && (otherWindows || (boundWindowID != nil && boundDocument != nil)) {
                for descriptor in descriptors {
                    let key = "\(pid):\(descriptor.windowID)"
                    guard let previous = self.cache[key], let version = previous.surface.documentVersion,
                          let document = previous.surface.document, boundDocument == nil || boundDocument == document,
                          !windows.contains(previous.window), MeetingWindowFocus.owned(previous.window, pid: pid) != nil
                    else { continue }
                    guard retained.count < 4 else { return nil }
                    retained.append((previous.window, descriptor.windowID, version))
                    windows.append(previous.window)
                }
            }
            guard windows.count <= 16 else { return nil }
            if let compared {
                let shown = try windows.compactMap { window in
                    try reader.frame(window).map { (window: window, frame: $0, title: try reader.string(window, kAXTitleAttribute as String)) }
                }
                switch Self.match(compared, among: shown.map { ($0.frame, $0.title) }, descriptors: descriptors) {
                case .absent: return []
                case .unclear: return nil
                case let .found(index): windows = [shown[index].window]
                }
            }
            var results: [MeetingCommunicationObservation] = []
            var candidateDocument: String?, candidateWindows = 0
            for window in windows {
                if otherWindows {
                    // Only the top-level document of a verified owner's windows.
                    // Do not enumerate tabs, history or page text.
                    guard browser, MeetingWindowFocus.owned(window, pid: pid) != nil,
                          let raw = try reader.string(window, kAXDocumentAttribute as String),
                          let doc = Self.documentIdentity(raw),
                          candidates.contains(where: { $0.matches(bundleIdentifier: application.bundleIdentifier, documentURL: doc) })
                    else { continue }
                    guard candidateDocument == nil || self.comparesAllWindows else { return nil }
                    candidateDocument = doc
                    candidateWindows += 1
                }
                guard let frame = try reader.frame(window),
                      let descriptor = MeetingMuteControlLocator.matchingWindow(processID: pid, frame: frame,
                        title: try reader.string(window, kAXTitleAttribute as String), windows: descriptors),
                      compared == nil || compared == descriptor.windowID else { continue }
                let key = "\(pid):\(descriptor.windowID)"
                let rediscover = Self.discoveryInterval(
                    browser: browser && (allowFocusedBrowserWindow || otherWindows),
                    document: boundDocument ?? candidateDocument, windowID: boundWindowID
                )
                var cached = self.cache[key]
                if ProcessInfo.processInfo.systemUptime - (self.lastDiscovery[key] ?? -.infinity) >= rediscover { cached = nil; self.cache[key] = nil }
                if let current = cached {
                    let controlsValid = try current.surface.controls.allSatisfy { try reader.validate($0.path) }
                    let areaValid = try current.areaPath.map { try reader.validate($0) } ?? true
                    if !CFEqual(current.window, window) || !controlsValid || !areaValid { cached = nil; self.cache[key] = nil }
                }
                if cached == nil {
                    let now = ProcessInfo.processInfo.systemUptime
                    guard now - (self.lastDiscovery[key] ?? -.infinity) >= rediscover else { continue }
                    if self.lastDiscovery.count >= 64, self.lastDiscovery[key] == nil, let oldest = self.lastDiscovery.min(by: { $0.value < $1.value })?.key { self.lastDiscovery[oldest] = nil; self.cache[oldest] = nil }
                    self.lastDiscovery[key] = now
                    var areaPath: [AXUIElement]?, browserURL: String?
                    if browser {
                        guard let path = try Hierarchy.outerDocument(in: window, reader: &reader), let area = path.last,
                              let rawURL = try reader.documentURL(area), let document = Self.documentIdentity(rawURL),
                              (boundDocument ?? candidateDocument).map({ $0 == document }) ?? true,
                              candidates.contains(where: { $0.matches(bundleIdentifier: application.bundleIdentifier, documentURL: document) }) else { continue }
                        areaPath = path
                        browserURL = rawURL
                    }
                    let matching = candidates.filter { $0.matches(bundleIdentifier: application.bundleIdentifier, documentURL: browserURL) }
                    let selectors = matching.flatMap { $0.descriptor.selectors }
                    let registrations = matching.compactMap { modules.registration(id: $0.descriptor.id) }
                    let depth = registrations.map(\.browserControlDepth).max() ?? 16
                    let connected = matching.flatMap { $0.descriptor.callRules.connected }
                    let microphones = matching.flatMap { $0.descriptor.microphoneRules.muted + $0.descriptor.microphoneRules.unmuted }
                    var anchors: [Hierarchy.Control] = [], buttons: [Hierarchy.Control] = [], phases: [Hierarchy.Control] = []
                    let frameRule = registrations.count == 1 ? registrations.first?.ownsEmbeddedCall : nil
                    let readsDOM = readsDOMIdentifiers(at: browserURL)
                    var surface = try Hierarchy.surface(
                        prefix: areaPath ?? [window],
                        browserURL: browserURL,
                        browserDepth: depth,
                        nativeDepth: nativeDepth,
                        ownsEmbeddedCall: frameRule,
                        reader: &reader
                    ) { item, reader in
                        guard let element = item.path.last else { return false }
                        let value = try self.control(element, ancestors: item.ancestors, readsDOMIdentifiers: readsDOM, reader: &reader)
                        guard selectors.contains(where: { $0.matches(value) }) else { return false }
                        if connected.contains(where: { $0.matches(value) }) { anchors.append(item) }
                        else if microphones.contains(where: { $0.matches(value) }) { buttons.append(item) }
                        else { phases.append(item) }
                        return true
                    }
                    if registrations.contains(where: \.readsControlsNearLeaveButton) {
                        // Keep conflicting phases. Never accept an arbitrary peer control or a tied toolbar.
                        let local = try Hierarchy.localMicrophone(
                            near: anchors, among: buttons, toolbar: registrations.count == 1 ? registrations.first?.toolbar : nil
                        ) { try reader.classes($0) }
                        surface = surface?.keeping(anchors + phases + local)
                    }
                    if self.comparesAllWindows, registrations.contains(where: \.callPageEndsWithLeaveButton) { surface?.leaveButton = anchors.first }
                    guard let surface else { return nil }
                    cached = CachedWindow(window: window, areaPath: areaPath, surface: surface)
                    if self.cache.count >= 32, let oldest = self.cache.keys.first { self.cache[oldest] = nil; self.lastDiscovery[oldest] = nil }
                    if !surface.controls.isEmpty { self.cache[key] = cached }
                }
                guard let current = cached else { continue }
                let document = current.surface.document
                if otherWindows {
                    guard let raw = try reader.string(window, kAXDocumentAttribute as String),
                          let candidateDocument, candidateDocument == document,
                          Self.documentIdentity(raw) == document else { return nil }
                }
                guard boundDocument == nil || boundDocument == document else { self.cache[key] = nil; continue }
                let readsDOM = readsDOMIdentifiers(at: document)
                let controls = try current.surface.controls.compactMap { item -> CommunicationControlSnapshot? in
                    guard let element = item.path.last else { return nil }
                    return try self.control(element, ancestors: item.ancestors, readsDOMIdentifiers: readsDOM, reader: &reader)
                }
                let snapshot = CommunicationObservationSnapshot(bundleIdentifier: application.bundleIdentifier, processID: pid,
                    windowID: descriptor.windowID, documentURL: document,
                    windowIdentifier: try reader.string(window, kAXIdentifierAttribute as String), windowTitle: descriptor.title, controls: controls)
                let evidence: CommunicationModuleEvidence?
                var muteOnly = false
                do {
                    evidence = try Self.resolve(snapshot, on: current.surface, modules: modules) { try reader.classes($0) }
                } catch ReadFailure.unverifiedMute {
                    // A stale toolbar cannot verify a window, select a page or permit later recovery.
                    guard boundWindowID == descriptor.windowID, boundDocument == document, document != nil else { return nil }
                    evidence = modules.resolve(snapshot)
                    muteOnly = true
                }
                guard try current.surface.stillOwnsFrames(reader: &reader) else { self.cache[key] = nil; continue }
                if let prior = retained.first(where: { $0.0 == window }) {
                    guard prior.1 == descriptor.windowID, prior.2 == current.surface.documentVersion,
                          let path = current.areaPath, try reader.validate(path),
                          try current.surface.controls.allSatisfy({ try reader.validate($0.path) })
                    else { return nil }
                }
                if let evidence {
                    results.append(.init(
                        snapshot: snapshot,
                        evidence: evidence,
                        acquiredAtHostTime: began,
                        documentVersion: current.surface.documentVersion,
                        muteOnly: muteOnly
                    ))
                }
            }
            if browser, allowFocusedBrowserWindow, (pinnedTab || listed.isEmpty && boundWindowID == nil), let window = initial.first {
                guard let current = try focused(&reader), CFEqual(window, current) else { return nil }
            }
            return Self.answersForAll(candidateWindows, results: results.count) ? results : nil
        } catch { return nil }
    }

    /// Dropping one of several windows in silence could make a competing call look unique.
    static func answersForAll(_ candidateWindows: Int, results: Int) -> Bool { candidateWindows <= 1 || results == candidateWindows }

    private enum ReadFailure: Error { case unverifiedToolbar, unverifiedMute }

    /// A page can reuse every AX node while changing the toolbar or the actions.
    /// Recheck both actions before using them to establish window or page ownership.
    static func resolve<Element: Equatable>(
        _ snapshot: CommunicationObservationSnapshot,
        on surface: MeetingCommunicationAXHierarchy<Element>.Surface,
        modules: MeetingCommunicationModuleSnapshot,
        classes: (Element) throws -> [String]
    ) throws -> CommunicationModuleEvidence? {
        guard let evidence = modules.resolve(snapshot) else { return nil }
        guard evidence.microphoneState != .indeterminate,
              let registration = modules.registration(id: evidence.moduleID),
              let toolbar = registration.toolbar, toolbar.requiredSectionClass != nil else { return evidence }

        let descriptor = registration.module.descriptor
        func matching(_ rules: [CommunicationControlSelector]) -> [MeetingCommunicationAXHierarchy<Element>.Control] {
            zip(surface.controls, snapshot.controls).compactMap { control, value in
                rules.contains { $0.matches(value) } ? control : nil
            }
        }
        let exits = matching(descriptor.callRules.connected)
        let microphones = matching(evidence.microphoneState == .muted
            ? descriptor.microphoneRules.muted : descriptor.microphoneRules.unmuted)
        guard surface.controls.count == snapshot.controls.count,
              exits.count == 1, microphones.count == 1,
              exits[0].path.last != microphones[0].path.last,
              try !MeetingCommunicationAXHierarchy<Element>.localMicrophone(
                  near: exits, among: microphones, toolbar: toolbar, classes: classes
              ).isEmpty else {
            // Dropping just this window could make a competing call look unique.
            throw evidence.microphoneState == .muted ? ReadFailure.unverifiedMute : ReadFailure.unverifiedToolbar
        }
        return evidence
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

    enum WindowMatch: Equatable { case absent, unclear, found(Int) }

    /// Two windows of an app can have one frame. A window whose title does not tell it from the others is unclear.
    static func match(
        _ windowID: UInt32,
        among windows: [(frame: CGRect, title: String?)],
        descriptors: [MeetingMuteControlLocator.WindowDescriptor]
    ) -> WindowMatch {
        guard let wanted = descriptors.first(where: { $0.windowID == windowID }) else { return .absent }
        let found = windows.indices.filter { index in
            MeetingMuteControlLocator.matchingWindow(
                processID: wanted.processID,
                frame: windows[index].frame,
                title: windows[index].title,
                windows: descriptors
            )?.windowID == windowID
        }
        guard found.count == 1 else { return .unclear }
        // A window can move after the list is read. The title of another window then shows that the frame is out of date.
        if let title = windows[found[0]].title, !title.isEmpty, title != wanted.title,
           descriptors.contains(where: { $0.title == title }) { return .unclear }
        return .found(found[0])
    }

    static func discoveryInterval(browser: Bool, document: String?, windowID: UInt32?) -> TimeInterval {
        browser && document != nil && windowID == nil ? 0.15 : 1
    }

    /// A full-screen browser can expose its focused window while AXWindows is empty.
    /// Only selected browsers, exact document matches and already bound observations opt in.
    static func observationWindows<Element: Equatable>(
        _ listed: [Element], allowFocused: Bool, requireFocused: Bool = false,
        focused: () throws -> Element?
    ) rethrows -> [Element] {
        if requireFocused {
            guard allowFocused, let window = try focused(), listed.isEmpty || listed.contains(window) else { return [] }
            return [window]
        }
        guard listed.isEmpty, allowFocused, let window = try focused() else { return listed }
        return [window]
    }

    static func nativeReading(
        bundleIdentifier: String,
        modules: MeetingCommunicationModuleSnapshot
    ) -> (depth: Int, readsDOMIdentifiers: Bool) {
        let registrations = modules.registrations.filter { $0.module.descriptor.nativeBundleIdentifiers.contains(bundleIdentifier) }
        return (registrations.map(\.nativeControlDepth).max() ?? 12, registrations.contains(where: \.readsNativeDOMIdentifiers))
    }

    static func readsPageIdentifiers(bundleIdentifier: String, document: String?, modules: MeetingCommunicationModuleSnapshot) -> Bool {
        modules.registrations.contains { $0.callVideoModule?.matches(bundleIdentifier: bundleIdentifier, documentURL: document) == true }
    }

    static func identifier(readsDOMIdentifiers: Bool, attribute: (String) throws -> String?) rethrows -> String? {
        if readsDOMIdentifiers, let identifier = try attribute("AXDOMIdentifier"), !identifier.isEmpty { return identifier }
        return try attribute(kAXIdentifierAttribute as String)
    }

    private func control(
        _ element: AXUIElement,
        ancestors: [String],
        readsDOMIdentifiers: Bool,
        reader: inout MeetingMuteControlLocator.Reader
    ) throws -> CommunicationControlSnapshot {
        let labels = try [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute]
            .compactMap { try reader.string(element, $0 as String) }.filter { $0.utf8.count <= 1024 }
        return .init(role: try reader.string(element, kAXRoleAttribute as String) ?? "",
            identifier: try Self.identifier(readsDOMIdentifiers: readsDOMIdentifiers) { try reader.string(element, $0) }, labels: labels,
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
