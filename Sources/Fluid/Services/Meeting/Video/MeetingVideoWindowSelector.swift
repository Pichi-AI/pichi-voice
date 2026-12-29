import Foundation
import PichiCallObservation

nonisolated struct MeetingVideoWindow: Equatable {
    let windowID: UInt32
    let processID: Int32
    let bundleIdentifier: String

    /// The system's window list has no bundle identifier, and looking it up can fail.
    func isSameWindow(as other: Self) -> Bool { self.windowID == other.windowID && self.processID == other.processID }
}

nonisolated enum MeetingVideoWindowStatus: Equatable {
    case source(MeetingVideoSource)
    case waiting
    case accessibilityDenied
}

/// Which window shows the recorded call, and when to look again. A nil application means the
/// audio of all programs is recorded, as in the microphone observation.
nonisolated struct MeetingVideoWindowSelector {
    enum Answer {
        case accessibilityDenied
        case unknown
        case windowGone
        case rows([MeetingCommunicationObservation])
    }

    private let application: MeetingApplicationIdentity?
    private let modules: MeetingCommunicationModuleSnapshot
    private(set) var status = MeetingVideoWindowStatus.waiting
    private var lastRequest = -Double.infinity
    private var searchingSince: TimeInterval?

    init(application: MeetingApplicationIdentity?, modules: MeetingCommunicationModuleSnapshot) {
        self.application = application
        self.modules = modules
    }

    var window: MeetingVideoWindow? {
        if case let .source(.window(window)) = self.status { window } else { nil }
    }

    /// Nil when there is no call window yet or its module does not name the frame.
    var sharingFrameTitle: String? {
        guard let bundleIdentifier = self.window?.bundleIdentifier else { return nil }
        return self.modules.registrations.first { self.allows($0.module.descriptor.id, bundleIdentifier) }?.sharingFrameTitle
    }

    var canFindWindow: Bool {
        self.modules.registrations.contains { registration in
            registration.module.descriptor.nativeBundleIdentifiers.contains(where: self.allows)
        }
    }

    func isDue(at uptime: TimeInterval) -> Bool {
        let searchedLong = self.searchingSince.map { self.lastRequest - $0 >= 30 } ?? false
        return uptime - self.lastRequest >= (self.window != nil || searchedLong ? 10 : 2)
    }

    mutating func begin(at uptime: TimeInterval) {
        self.lastRequest = uptime
        if self.window == nil, self.searchingSince == nil { self.searchingSince = uptime }
    }

    func candidates(among owners: [MeetingProcessOwner]) -> [MeetingApplicationIdentity] {
        let allowed = owners.filter { self.allows($0.bundleIdentifier) }
        var selected: [MeetingProcessOwner] = []
        if let application = self.application, application.capturesAllInstances != true {
            selected = allowed.filter { $0.processID == application.processID }
        }
        // Audio capture also rebinds to the same program after its selected process exits.
        return (selected.isEmpty ? allowed : selected).map {
            .init(bundleIdentifier: $0.bundleIdentifier, processID: $0.processID, displayName: $0.bundleIdentifier)
        }
    }

    mutating func accept(_ answer: Answer) {
        let wasDenied = self.status == .accessibilityDenied
        switch answer {
        case .accessibilityDenied:
            self.status = .accessibilityDenied
            return
        case .unknown:
            if self.window == nil { self.status = .waiting }
        case .windowGone:
            self.status = .waiting
        case let .rows(rows):
            if let window = self.window {
                if rows.contains(where: { Self.shows(window, $0) && [.ended, .prejoin, .ringing].contains($0.evidence.callState) }) {
                    self.status = .waiting
                }
            } else {
                let calls = rows.filter(self.isRecordableCall)
                self.status = calls.count == 1 ? .source(.window(Self.window(of: calls[0]))) : .waiting
            }
        }
        if self.window != nil { self.searchingSince = nil } else if wasDenied { self.searchingSince = self.lastRequest }
    }

    private func allows(_ bundleIdentifier: String) -> Bool {
        guard self.application == nil || self.application?.bundleIdentifier == bundleIdentifier else { return false }
        return self.modules.registry.candidates(bundleIdentifier: bundleIdentifier).contains {
            self.allows($0.descriptor.id, bundleIdentifier)
        }
    }

    private func allows(_ moduleID: String, _ bundleIdentifier: String) -> Bool {
        guard let registration = self.modules.registration(id: moduleID) else { return false }
        return registration.allowsCallWindowVideo && registration.module.descriptor.nativeBundleIdentifiers.contains(bundleIdentifier)
    }

    private func isRecordableCall(_ row: MeetingCommunicationObservation) -> Bool {
        [.inCall, .onHold].contains(row.evidence.callState) && self.allows(row.snapshot.bundleIdentifier)
            && self.allows(row.evidence.moduleID, row.snapshot.bundleIdentifier)
    }

    private static func window(of row: MeetingCommunicationObservation) -> MeetingVideoWindow {
        .init(windowID: row.snapshot.windowID, processID: row.snapshot.processID, bundleIdentifier: row.snapshot.bundleIdentifier)
    }

    private static func shows(_ window: MeetingVideoWindow, _ row: MeetingCommunicationObservation) -> Bool {
        self.window(of: row) == window
    }
}
