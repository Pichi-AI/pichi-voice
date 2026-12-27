#if os(macOS)
import AppKit
import ApplicationServices
import PichiCallObservation

/// Called only for a verified audio-input owner. A microphone meter, an app
/// title or a URL alone cannot identify an unregistered conferencing service.
@MainActor
final class MeetingGenericCallReader {
    private let queue = DispatchQueue(label: "meeting.generic.controls", qos: .userInitiated)

    func connectedWindow(processID: Int32, bundleIdentifier: String, browser: Bool, allowWeb: Bool) async -> MeetingGenericCallMatch? {
        // The service has one poll slot. A manual Start can overlap it and
        // must wait on the same serial AX queue, never simulate a lost window.
        guard !Task.isCancelled, processID > 0, processID != ProcessInfo.processInfo.processIdentifier,
              !bundleIdentifier.isEmpty, !MeetingAppRegistry.isNativeMeetingApp(bundleIdentifier: bundleIdentifier) else { return nil }
        let match: MeetingGenericCallMatch? = await withCheckedContinuation { continuation in
            queue.async {
                guard AXIsProcessTrusted() else { return continuation.resume(returning: nil) }
                let reader = MeetingMuteControlLocator.Reader()
                let scan = MeetingGenericCallScan(reader: reader)
                continuation.resume(returning: scan.match(processID: processID, bundleIdentifier: bundleIdentifier, browser: browser, allowWeb: allowWeb))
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
    mutating func enabled(_ button: Element) throws -> Bool
    mutating func validate(_ path: [Element]) throws -> Bool
}

extension MeetingMuteControlLocator.Reader: MeetingGenericCallReading {
    mutating func activeWindow(pid: Int32, bundle: String) throws -> AXUIElement? {
        guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == pid,
              front.bundleIdentifier == bundle, !front.isTerminated else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard let focused = try value(app, kAXFocusedWindowAttribute as String) else {
            guard MeetingAppRegistry.isBrowserApp(bundleIdentifier: bundle) else { return nil }
            return try MeetingWindowFocus.recover(app: app, pid: pid, reader: &self)
        }
        guard let window = MeetingWindowFocus.owned(focused, pid: pid),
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

    mutating func enabled(_ button: AXUIElement) throws -> Bool {
        try value(button, kAXEnabledAttribute as String) as? Bool == true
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
    private var native = false

    init(reader: Reader) { self.reader = reader }

    mutating func role(_ node: Element) throws -> String {
        let role = try reader.role(node)
        guard !role.isEmpty, !["AXDialog", "AXSheet", "AXPopover", "AXDrawer", "AXAlert"].contains(role),
              !(native && role == "AXWebArea") else { throw Refusal.ambiguous }
        return role
    }

    mutating func children(_ element: Element) throws -> [Element] { try reader.children(element) }
    mutating func documentURL(_ element: Element) throws -> String? { try reader.documentURL(element) }
    func identifier(_ element: Element) -> String? { nil }

    func match(processID: Int32, bundleIdentifier: String, browser: Bool, allowWeb: Bool = true) -> MeetingGenericCallMatch? {
        var scan = self
        // Refuse even the document URL of an unregistered browser or an embedded web view.
        if !allowWeb {
            guard !browser else { return nil }
            scan.native = true
        }
        do {
            guard let window = try scan.reader.activeWindow(pid: processID, bundle: bundleIdentifier) else { return nil }
            let area = try Hierarchy.outerDocument(in: window, reader: &scan)
            let url: String?
            if let top = area?.last {
                guard allowWeb, let raw = try scan.documentURL(top), GenericCallControls.eligible(raw) else { return nil }
                url = raw
            } else {
                guard !browser else { return nil }
                // outerDocument also returns nil for multiple visible documents.
                // A native scan must then reject any web area, including split views.
                scan.native = true
                url = nil
            }

            var exits: [Hierarchy.Control] = [], mics: [Hierarchy.Control] = []
            var rosters: [Hierarchy.Control] = []
            var cameras: [Hierarchy.Control] = [], shares: [Hierarchy.Control] = []
            var exitAction: GenericCallControls?
            let surface = try Hierarchy.surface(prefix: area ?? [window], browserURL: url, reader: &scan) { control, scan in
                guard let element = control.path.last else { return false }
                guard let action = GenericCallControls.action(try scan.reader.labels(element)) else { return false }
                switch action {
                case .preview: throw Refusal.ambiguous
                case .exit, .finish: exits.append(control); exitAction = action
                case .mute, .unmute: mics.append(control)
                case .participants: rosters.append(control)
                case .camera: cameras.append(control)
                case .share: shares.append(control)
                }
                return true
            }

            guard let surface, exits.count == 1, mics.count == 1, let exitAction else { return nil }
            let close = exits[0].path, mic = mics[0].path
            guard let exitButton = close.last, let micButton = mic.last,
                  try ["AXButton", "AXPopUpButton"].contains(scan.reader.role(exitButton)),
                  try ["AXButton", "AXCheckBox", "AXToggleButton"].contains(scan.reader.role(micButton)) else { return nil }
            if Hierarchy.localMicrophone(near: exits, among: mics).isEmpty {
                // A native toolbar can be a direct child of the window. A pair
                // of arbitrary window-level controls still does not count.
                guard scan.native, close.count == 3, mic.count == 3, close[1] == mic[1],
                      try scan.reader.role(close[1]) == "AXToolbar" else { return nil }
            }
            var participantCount: Int?
            if exitAction == .finish {
                // A short Finish action is also used by recorders and device
                // tests. Require two more live actions in this same web toolbar.
                let nearbyCameras = Hierarchy.closest(to: exits[0], among: cameras)
                let nearbyShares = Hierarchy.closest(to: exits[0], among: shares)
                guard area != nil, nearbyCameras.count == 1, nearbyShares.count == 1,
                      let camera = nearbyCameras[0].path.last, let share = nearbyShares[0].path.last,
                      try scan.reader.enabled(camera), try scan.reader.enabled(share),
                      try GenericCallControls.action(scan.reader.labels(camera)) == .camera,
                      try GenericCallControls.action(scan.reader.labels(share)) == .share else { return nil }
            }
            if rosters.count == 1, let roster = rosters.first,
               Hierarchy.closest(to: exits[0], among: [roster]).count == 1,
               let participants = roster.path.last,
               case let .participants(count) = try GenericCallControls.action(scan.reader.labels(participants)) {
                participantCount = count
            }
            guard try surface.controls.allSatisfy({ try scan.reader.validate($0.path) }),
                  try scan.reader.enabled(exitButton), try scan.reader.enabled(micButton),
                  try GenericCallControls.action(scan.reader.labels(exitButton)) == exitAction,
                  let microphone = try GenericCallControls.action(scan.reader.labels(micButton)),
                  microphone == .mute || microphone == .unmute,
                  let id = try scan.reader.windowID(window, pid: processID, bundle: bundleIdentifier), id != 0,
                  try surface.stillOwnsFrames(reader: &scan),
                  try scan.reader.activeWindow(pid: processID, bundle: bundleIdentifier) == window else { return nil }
            return MeetingGenericCallMatch(
                windowID: id,
                documentID: surface.urlFingerprint,
                microphoneState: microphone == .unmute ? .muted : .unmuted,
                participantCount: participantCount
            )
        } catch { return nil }
    }
}

private nonisolated enum GenericCallControls: Equatable {
    case exit, mute, unmute, preview, finish, camera, share
    case participants(Int)

    /// Normalize once per label. Only a potential shortcut suffix needs the
    /// shared selector's stricter check, never a second AX read per unrelated button.
    static func action(_ labels: [String]) -> Self? {
        var result: Self?
        for label in labels {
            let text = label.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
            let name = text.range(of: " (").map { String(text[..<$0.lowerBound]) } ?? text
            let action: Self
            switch name {
            case "завершить", "finish": action = .finish
            case "включить камеру", "выключить камеру", "отключить камеру", "start camera", "stop camera",
                 "turn on camera", "turn off camera": action = .camera
            case "показать экран", "показать экран в режиме текст", "показать экран в режиме движение",
                 "начать демонстрацию экрана", "share screen", "start sharing your screen": action = .share
            case "leave call", "end call", "hang up", "leave meeting", "leave the meeting", "end meeting", "leave conference",
                 "покинуть звонок", "выйти из звонка", "завершить звонок", "завершить вызов",
                 "покинуть встречу", "выйти из встречи", "завершить встречу", "выйти из конференции":
                action = .exit
            case "mute", "mute microphone", "turn off microphone", "mute my audio",
                 "отключить микрофон", "выключить микрофон", "выключить мой звук":
                action = .mute
            case "unmute", "unmute microphone", "turn on microphone", "unmute my audio",
                 "включить микрофон", "включить мой звук":
                action = .unmute
            case "join", "join now", "join meeting", "ask to join", "rejoin", "start meeting", "accept call",
                 "test microphone", "test mic", "test speaker", "test audio", "check speakers",
                 "log-in", "log in", "sign in", "join options", "i am the host", "войти", "войти в аккаунт",
                 "создать встречу", "создать видеовстречу", "настройки и проверка звука", "остаться",
                 "присоединиться", "присоединиться к встрече", "запросить доступ", "подключиться", "вернуться в звонок",
                 "проверить микрофон", "проверка микрофона", "проверить звук", "ответить":
                return .preview
            default:
                // Only an explicit count on a roster action in the call toolbar.
                // Never infer presence or activity from arbitrary page numbers.
                let parts = name.split(separator: " ")
                guard parts.count == 5, parts[0] == "open" || parts[0] == "close",
                      parts[1] == "participants", parts[2] == "panel.",
                      parts[4] == "participants" || parts[4] == "participant",
                      let count = Int(parts[3]), (1...100_000).contains(count) else { continue }
                action = .participants(count)
            }
            if text != name, !MeetingCommunicationProfiles.button([name]).matches(.init(role: "AXButton", labels: [text])) { continue }
            if let result, result != action { return .preview }
            result = action
        }
        return result
    }

    private static let excluded: Set<String> = ["settings", "preferences", "test", "test-webrtc", "prejoin", "pre-join", "lobby", "login", "signin"]

    static func eligible(_ raw: String) -> Bool {
        guard let clean = MeetingCommunicationAXProbe.documentIdentity(raw),
              let url = URLComponents(string: clean), let host = url.host, !host.isEmpty else { return false }
        // Some clients use hash routes even for their audio setup screen.
        for route in [url.path, URLComponents(string: raw)?.fragment ?? ""] {
            let parts = route.lowercased().split { $0 == "/" || $0 == "?" }
            if parts.contains(where: { excluded.contains(String($0)) }) { return false }
        }
        return !MeetingCommunicationModuleHost.snapshot.registrations.contains {
            $0.module.descriptor.urlRules.contains { rule in
                host == rule.host || (rule.allowsSubdomains && host.hasSuffix("." + rule.host))
            }
        }
    }
}
#endif
