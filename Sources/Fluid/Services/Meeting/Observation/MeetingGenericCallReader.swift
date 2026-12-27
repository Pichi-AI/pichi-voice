#if os(macOS)
import AppKit
import ApplicationServices
import PichiCallObservation

/// Called only for a verified audio-input owner. A microphone meter, an app
/// title or a URL alone cannot identify an unregistered conferencing service.
@MainActor
final class MeetingGenericCallReader {
    private let queue = DispatchQueue(label: "meeting.generic.controls", qos: .userInitiated)
    private var reading = false

    func connectedWindow(processID: Int32, bundleIdentifier: String, browser: Bool) async -> MeetingGenericCallMatch? {
        guard !reading, !Task.isCancelled, processID > 0, processID != ProcessInfo.processInfo.processIdentifier,
              !bundleIdentifier.isEmpty, !MeetingAppRegistry.isNativeMeetingApp(bundleIdentifier: bundleIdentifier) else { return nil }
        reading = true
        defer { reading = false }
        let match: MeetingGenericCallMatch? = await withCheckedContinuation { continuation in
            queue.async {
                guard AXIsProcessTrusted() else { return continuation.resume(returning: nil) }
                let reader = MeetingMuteControlLocator.Reader()
                let scan = MeetingGenericCallScan(reader: reader)
                continuation.resume(returning: scan.match(processID: processID, bundleIdentifier: bundleIdentifier, browser: browser))
            }
        }
        return Task.isCancelled ? nil : match
    }
}

/// Keep the same bounded AX reader, focused document walk and toolbar ownership
/// rules as the registered modules. Only control labels are eligible as evidence.
nonisolated protocol MeetingGenericCallReading: MeetingCommunicationAXHierarchyReading {
    mutating func activeWindow(pid: Int32, bundle: String) throws -> Element?
    mutating func windowID(_ window: Element, pid: Int32, bundle: String) throws -> UInt32?
    mutating func labels(_ button: Element) throws -> [String]
    mutating func validate(_ path: [Element]) throws -> Bool
}

extension MeetingMuteControlLocator.Reader: MeetingGenericCallReading {
    mutating func activeWindow(pid: Int32, bundle: String) throws -> AXUIElement? {
        guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == pid,
              front.bundleIdentifier == bundle, !front.isTerminated,
              let value = try value(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as String),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast - verified type above
        let window = value as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(window, &owner) == .success, owner == pid,
              try role(window) == "AXWindow",
              try string(window, kAXSubroleAttribute as String) == "AXStandardWindow",
              try self.value(window, kAXModalAttribute as String) as? Bool != true else { return nil }
        return window
    }

    mutating func windowID(_ window: AXUIElement, pid: Int32, bundle: String) throws -> UInt32? {
        guard let frame = try frame(window),
              let records = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              records.count <= 4096,
              let windows = MeetingCommunicationAXProbe.windowDescriptors(
                  records,
                  application: MeetingApplicationIdentity(bundleIdentifier: bundle, processID: pid, displayName: bundle),
                  processID: pid,
                  boundWindowID: nil
              ) else { return nil }
        // No title fallback: sibling windows at the exact same position are ambiguous.
        return MeetingMuteControlLocator.matchingWindow(processID: pid, frame: frame, title: nil, windows: windows)?.windowID
    }

    mutating func labels(_ button: AXUIElement) throws -> [String] {
        try [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { key in
            guard let text = try string(button, key as String), text.utf8.count <= 192 else { return nil }
            return text
        }
    }
}

nonisolated struct MeetingGenericCallScan<Reader: MeetingGenericCallReading>: MeetingCommunicationAXHierarchyReading {
    typealias Element = Reader.Element
    typealias Hierarchy = MeetingCommunicationAXHierarchy<Element>
    private enum Refusal: Error { case ambiguous }
    var reader: Reader
    var native = false

    mutating func role(_ node: Element) throws -> String {
        let role = try reader.role(node)
        guard !role.isEmpty, !["AXDialog", "AXSheet", "AXPopover", "AXDrawer", "AXAlert"].contains(role),
              !(native && role == "AXWebArea") else { throw Refusal.ambiguous }
        return role
    }

    mutating func children(_ element: Element) throws -> [Element] { try reader.children(element) }
    mutating func documentURL(_ element: Element) throws -> String? { try reader.documentURL(element) }
    func identifier(_ element: Element) -> String? { nil }

    func match(processID: Int32, bundleIdentifier: String, browser: Bool) -> MeetingGenericCallMatch? {
        var scan = self
        do {
            guard let window = try scan.reader.activeWindow(pid: processID, bundle: bundleIdentifier) else { return nil }
            let area = try Hierarchy.outerDocument(in: window, reader: &scan)
            let url: String?
            if let top = area?.last {
                guard let raw = try scan.documentURL(top), GenericCallControls.eligible(raw) else { return nil }
                url = raw
            } else {
                guard !browser else { return nil }
                // outerDocument also returns nil for multiple visible documents.
                // A native scan must then reject any web area, including split views.
                scan.native = true
                url = nil
            }

            var exits: [Hierarchy.Control] = [], mics: [Hierarchy.Control] = []
            let surface = try Hierarchy.surface(prefix: area ?? [window], browserURL: url, reader: &scan) { control, scan in
                guard let element = control.path.last else { return false }
                let labels = try scan.reader.labels(element)
                let role = try scan.reader.role(element)
                let button = CommunicationControlSnapshot(role: role, labels: labels)
                guard !GenericCallControls.prejoin.matches(button) else { throw Refusal.ambiguous }
                let exit = GenericCallControls.exits.contains { $0.matches(button) }
                let mic = GenericCallControls.microphone.matches(button)
                guard !(exit && mic) else { throw Refusal.ambiguous }
                if exit { exits.append(control) }
                if mic { mics.append(control) }
                return exit || mic
            }

            guard let surface, exits.count == 1, mics.count == 1,
                  Hierarchy.localMicrophone(near: exits, among: mics).count == 1,
                  try surface.controls.allSatisfy({ try scan.reader.validate($0.path) }),
                  let id = try scan.reader.windowID(window, pid: processID, bundle: bundleIdentifier), id != 0,
                  try surface.stillOwnsFrames(reader: &scan),
                  try scan.reader.activeWindow(pid: processID, bundle: bundleIdentifier) == window else { return nil }
            return MeetingGenericCallMatch(windowID: id, documentID: surface.urlFingerprint)
        } catch { return nil }
    }
}

private nonisolated enum GenericCallControls {
    static let exits = ["AXButton", "AXPopUpButton"].map {
        CommunicationControlSelector(role: $0,
                                     labels: [
            "Leave call", "End call", "Hang up", "Leave meeting", "End meeting", "Leave conference",
            "Покинуть звонок", "Выйти из звонка", "Завершить звонок", "Завершить вызов",
            "Покинуть встречу", "Выйти из встречи", "Завершить встречу", "Выйти из конференции"
                                     ],
                                     allowsShortcutSuffix: true)
    }
    static let microphone = MeetingCommunicationProfiles.button([
        "Mute", "Unmute", "Mute microphone", "Unmute microphone", "Turn on microphone", "Turn off microphone",
        "Mute my audio", "Unmute my audio", "Включить микрофон", "Отключить микрофон", "Выключить микрофон",
        "Включить мой звук", "Выключить мой звук"
    ])
    static let prejoin = MeetingCommunicationProfiles.button([
        "Join", "Join now", "Join meeting", "Ask to join", "Rejoin", "Start meeting", "Accept call",
        "Test microphone", "Test mic", "Test speaker", "Test audio", "Check speakers",
        "Присоединиться", "Присоединиться к встрече", "Запросить доступ", "Подключиться", "Вернуться в звонок",
        "Проверить микрофон", "Проверка микрофона", "Проверить звук", "Ответить"
    ])

    static func eligible(_ raw: String) -> Bool {
        guard let clean = MeetingCommunicationAXProbe.documentIdentity(raw),
              let url = URLComponents(string: clean), let host = url.host, !host.isEmpty else { return false }
        let excluded: Set<String> = ["settings", "preferences", "test", "test-webrtc", "prejoin", "pre-join", "lobby", "login", "signin"]
        guard !url.path.lowercased().split(separator: "/").contains(where: { excluded.contains(String($0)) }) else { return false }
        return !MeetingCommunicationModuleHost.snapshot.registrations.contains {
            $0.module.descriptor.urlRules.contains { rule in
                host == rule.host || (rule.allowsSubdomains && host.hasSuffix("." + rule.host))
            }
        }
    }
}
#endif
