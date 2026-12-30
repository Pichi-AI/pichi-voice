#if os(macOS)
import ApplicationServices
import Foundation

/// Read only structural attributes while looking for the document that owns a call.
nonisolated protocol MeetingCommunicationAXHierarchyReading {
    associatedtype Element: Equatable
    mutating func role(_ element: Element) throws -> String
    mutating func documentURL(_ element: Element) throws -> String?
    mutating func children(_ element: Element) throws -> [Element]
    mutating func identifier(_ element: Element) throws -> String?
}

extension MeetingMuteControlLocator.Reader: MeetingCommunicationAXHierarchyReading {
    mutating func role(_ element: AXUIElement) throws -> String {
        try self.visit()
        return try self.string(element, kAXRoleAttribute as String) ?? ""
    }

    mutating func documentURL(_ element: AXUIElement) throws -> String? { try self.string(element, "AXURL") }
    mutating func children(_ element: AXUIElement) throws -> [AXUIElement] { try self.elements(element) }
    mutating func identifier(_ element: AXUIElement) throws -> String? { try self.string(element, kAXIdentifierAttribute as String) }
}

nonisolated struct MeetingCommunicationAXHierarchy<Element: Equatable> {
    struct Control {
        let path: [Element]
        let ancestors: [String]
    }

    struct DocumentVersion: Equatable {
        let urlFingerprint: Int
        let frames: [Element]
        var embeddedFingerprint: Int?
        var leaveButton: Element?
    }

    struct Surface {
        let document: String?
        // An in-process discriminator also distinguishes SPA navigation in query/fragment.
        // The raw URL can contain credentials for the room and is never cached or published.
        let urlFingerprint: Int?
        let frames: [Element]
        let controls: [Control]
        var embeddedFingerprint: Int?
        /// Set when the page belongs to the call only as long as this button is in it.
        var leaveButton: Control?

        var documentVersion: DocumentVersion? {
            self.urlFingerprint.map {
                DocumentVersion(
                    urlFingerprint: $0,
                    frames: self.frames,
                    embeddedFingerprint: self.embeddedFingerprint,
                    leaveButton: self.leaveButton?.path.last
                )
            }
        }

        func keeping(_ controls: [Control]) -> Self {
            Self(document: self.document, urlFingerprint: self.urlFingerprint, frames: self.frames,
                 controls: controls, embeddedFingerprint: self.embeddedFingerprint)
        }

        func stillOwnsFrames<R: MeetingCommunicationAXHierarchyReading>(reader: inout R) throws -> Bool where R.Element == Element {
            guard let top = self.frames.first else { return self.document == nil }
            guard let url = try reader.documentURL(top), url.hashValue == self.urlFingerprint,
                  MeetingCommunicationAXProbe.documentIdentity(url) == self.document else { return false }
            if let path = self.leaveButton?.path {
                guard path.count > 1, try reader.children(path[path.count - 2]).contains(path[path.count - 1]) else { return false }
            }
            if let embeddedFingerprint {
                guard self.frames.count == 2, let child = try reader.documentURL(self.frames[1]) else { return false }
                return child.hashValue == embeddedFingerprint
            }
            return try self.frames.dropFirst().allSatisfy { try reader.documentURL($0) == url }
        }
    }

    static func localMicrophone(near anchors: [Control], among buttons: [Control]) -> [Control] {
        guard anchors.count == 1 else { return [] }
        let candidates = self.closest(to: anchors[0], among: buttons)
        return candidates.count == 1 ? candidates : []
    }

    /// Some call toolbars nest the microphone and Leave in separate groups.
    /// Both controls must be rooted in the same verified toolbar. Never take
    /// an identically labelled control from a tile, a roster or a second window.
    static func localMicrophone(
        near anchors: [Control],
        among buttons: [Control],
        toolbar: MeetingCommunicationModuleRegistration.Toolbar?,
        classes: (Element) throws -> [String]
    ) rethrows -> [Control] {
        guard anchors.count == 1, let anchor = anchors.first else { return [] }
        guard let toolbar else { return localMicrophone(near: anchors, among: buttons) }
        func contains(_ values: [String], _ name: String) -> Bool {
            values.contains { $0 == name || $0.hasPrefix(name + "_") }
        }
        func root(_ control: Control, marker: String) throws -> Element? {
            var marked = false
            let opposite = marker == toolbar.leave ? toolbar.localMicrophone : toolbar.leave
            for node in control.path.dropLast().suffix(7).reversed() {
                let labels = try classes(node)
                // A flattened group carrying both wrappers cannot distinguish the two actions.
                if toolbar.requiredSectionClass != nil, contains(labels, opposite) { return nil }
                if contains(labels, toolbar.root) {
                    if let section = toolbar.requiredSectionClass, !contains(labels, section) { return nil }
                    return marked ? node : nil
                }
                if contains(labels, marker) { marked = true }
            }
            return nil
        }
        guard let bar = try root(anchor, marker: toolbar.leave) else {
            guard toolbar.requiredSectionClass == nil else { return [] }
            return localMicrophone(near: anchors, among: buttons)
        }
        let verified = try buttons.filter { try root($0, marker: toolbar.localMicrophone) == bar }
        return verified.count == 1 ? verified : []
    }

    static func closest(to anchor: Control, among controls: [Control]) -> [Control] {
        let shared = controls.map { control in zip(control.path, anchor.path).prefix { $0.0 == $0.1 }.count }
        // Buttons may be wrapped within a common toolbar. A shared stage or
        // document is not enough to authorize a remote participant's microphone.
        guard let nearest = shared.max(), nearest == anchor.path.count - 1, nearest >= 3 else { return [] }
        return zip(controls, shared).filter { $0.1 == nearest }.map(\.0)
    }

    static func outerDocument<R: MeetingCommunicationAXHierarchyReading>(in window: Element, reader: inout R) throws -> [Element]? where R.Element == Element {
        var pending = [[window]], found: [Element]?
        while let path = pending.popLast(), let node = path.last {
            let role = try reader.role(node)
            if role == "AXWebArea" {
                guard found == nil else { return nil }
                found = path
                continue
            }
            guard path.count <= 9, MeetingCommunicationAXTraversal.descends(role: role, depth: path.count - 1),
                  !["AXToolbar", "AXButton", "AXPopUpButton"].contains(role) else { continue }
            for child in try reader.children(node) { pending.append(path + [child]) }
            guard pending.count <= 128 else { return nil }
        }
        return found
    }

    /// Keep controls from a single document. An iframe may represent a different call even
    /// on the same conferencing host. A matching call and microphone from separate frames
    /// must never combine into a microphone admission decision.
    static func surface<R: MeetingCommunicationAXHierarchyReading>(prefix: [Element], browserURL: String?, browserDepth: Int = 16, nativeDepth: Int = 12,
        ownsEmbeddedCall: (@Sendable (String, String) -> Bool)? = nil, reader: inout R,
        relevant: (Control, inout R) throws -> Bool) throws -> Surface? where R.Element == Element {
        guard let root = prefix.last else { return nil }
        let document = browserURL.flatMap(MeetingCommunicationAXProbe.documentIdentity)
        guard browserURL == nil || document != nil else { return nil }
        let outerFrame = browserURL == nil ? [] : [root]
        var pending: [([Element], [String], [Element])] = [(prefix, [], outerFrame)]
        var embedded: (frames: [Element], fingerprint: Int)?
        var candidates: [(Control, [Element])] = []
        while let (path, ancestors, inheritedFrames) = pending.popLast(), let node = path.last {
            let role = try reader.role(node)
            var frames = inheritedFrames
            if let browserURL, role == "AXWebArea", path.count > prefix.count {
                guard let url = try reader.documentURL(node) else { continue }
                if url != browserURL {
                    guard frames.count == 1, ownsEmbeddedCall?(browserURL, url) == true else { continue }
                    guard embedded == nil else { return nil }
                    embedded = (frames + [node], url.hashValue)
                }
                frames.append(node)
            }
            if ["AXButton", "AXCheckBox", "AXSwitch", "AXToggleButton", "AXMenuButton", "AXPopUpButton"].contains(role) {
                guard candidates.count < 128 else { return nil }
                candidates.append((Control(path: path, ancestors: ancestors), frames))
                continue
            }
            // Meet nests its own microphone thirteen levels below the web area.
            // Keep the node, attribute and time budgets shared with the bounded reader.
            guard MeetingCommunicationAXTraversal.descends(role: role, depth: path.count - prefix.count,
                                                           maximumDepth: browserURL == nil ? nativeDepth : browserDepth) else { continue }
            let next = ancestors + (try reader.identifier(node).map { [$0] } ?? [])
            for child in try reader.children(node) { pending.append((path + [child], next, frames)) }
            guard pending.count <= 512 else { return nil }
        }
        // Decide which frame owns the call before asking the selectors about
        // buttons. A sidebar mute or hang-up must not enter the frame's toolbar.
        var controls: [Control] = [], owner: [Element]? = embedded?.frames
        for (control, frames) in candidates {
            if let embedded, embedded.frames != frames { continue }
            if try relevant(control, &reader) {
                guard controls.count < 32, owner == nil || owner == frames else { return nil }
                owner = frames
                controls.append(control)
            }
        }
        return .init(document: document, urlFingerprint: browserURL?.hashValue, frames: owner ?? outerFrame,
                     controls: controls, embeddedFingerprint: embedded?.fingerprint)
    }
}
typealias MeetingAXDocumentVersion = MeetingCommunicationAXHierarchy<AXUIElement>.DocumentVersion

// Only immutable element identities cross queues for equality. AX attribute reads stay on the probe.
extension MeetingCommunicationAXHierarchy.DocumentVersion: @unchecked Sendable where Element == AXUIElement {}
#endif
