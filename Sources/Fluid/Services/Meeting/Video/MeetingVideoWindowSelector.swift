import CoreGraphics
import Foundation
import PichiCallObservation

nonisolated struct MeetingCallWindow: Equatable {
    let windowID: UInt32
    let processID: Int32
    let bundleIdentifier: String

    /// The system's window list has no bundle identifier, and looking it up can fail.
    func isSameWindow(as other: Self) -> Bool { self.windowID == other.windowID && self.processID == other.processID }
}

nonisolated extension MeetingCommunicationModuleSnapshot {
    var callWindowVideoApplications: [String] {
        self.registrations.filter(\.allowsCallWindowVideo).map(\.module.descriptor)
            .filter { !$0.nativeBundleIdentifiers.isEmpty }.map(\.displayName)
    }

    var callPageVideoServices: [String] {
        self.registrations.filter { $0.allowsCallPageVideo && !$0.callPageVideoBrowsers.isEmpty }.map(\.module.descriptor.displayName)
    }

    var sharingVideoApplications: [String] {
        // A service whose app does not show what is shared is left out, even if its page does.
        self.registrations.filter {
            $0.allowsCallWindowVideo ? $0.sharingFrameTitle != nil : $0.allowsCallPageVideo && $0.callPageVideoBrowsers.contains { $0.sharing != nil }
        }.map(\.module.descriptor.displayName)
    }
}

nonisolated enum MeetingVideoWindowStatus: Equatable {
    case source(MeetingVideoSource)
    case shared(MeetingVideoSource)
    /// Its pictures wait for a check that the page still shares it.
    case sharedFromPage(MeetingVideoSource)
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
    /// False while the found page is not in its window: another tab is open, or the page moved to a window of its own.
    private(set) var isPageShown = true
    private var pageModuleID: String?
    /// Where the detector saw the recorded call. It can be any window of the program, so its buttons still have to show a call.
    private var hintedWindowID: UInt32?
    /// How many searches wait for a hinted window without an answer before another window can be taken.
    private var hintWaits = 2

    init(application: MeetingApplicationIdentity?, modules: MeetingCommunicationModuleSnapshot) {
        self.application = application
        self.modules = modules
        self.hintedWindowID = application?.capturesAllInstances == true ? nil : application?.windowID
    }

    var window: MeetingCallWindow? {
        switch self.status {
        case let .source(.window(window)): window
        case let .source(.page(page)): page.window
        default: nil
        }
    }

    var page: MeetingCallPage? {
        if case let .source(.page(page)) = self.status { page } else { nil }
    }

    var sharingSigns: MeetingBrowserSharingSigns? {
        guard let page = self.page, let moduleID = self.pageModuleID else { return nil }
        return self.modules.registration(id: moduleID)?.callPageVideoBrowsers
            .first { $0.bundleIdentifier == page.window.bundleIdentifier }?.sharing
    }

    private var isSearching: Bool { self.window == nil || !self.isPageShown }

    /// Whether the program of the call window, or while there is none any that is searched, draws a frame with a known title.
    var canFollowSharing: Bool {
        guard self.status != .accessibilityDenied else { return false }
        let bundleIdentifiers = self.window.map { [$0.bundleIdentifier] }
            ?? self.modules.registrations.flatMap { $0.module.descriptor.nativeBundleIdentifiers }
        return bundleIdentifiers.contains { self.sharingFrameTitle(of: $0) != nil }
    }

    var canFindWindow: Bool {
        self.modules.registrations.contains { registration in
            registration.module.descriptor.nativeBundleIdentifiers.contains(where: self.allows)
                || registration.callPageVideoBrowsers.contains { self.allowsPage($0.bundleIdentifier) }
        }
    }

    func isDue(at uptime: TimeInterval) -> Bool {
        let searchedLong = self.searchingSince.map { self.lastRequest - $0 >= 30 } ?? false
        return uptime - self.lastRequest >= (!self.isSearching || searchedLong ? 10 : 2)
    }

    mutating func begin(at uptime: TimeInterval) {
        self.lastRequest = uptime
        if self.isSearching, self.searchingSince == nil { self.searchingSince = uptime }
    }

    mutating func notePage(isShown: Bool) {
        self.isPageShown = isShown
        if !self.isSearching { self.searchingSince = nil }
    }

    /// Nobody would tell when the user leaves this page.
    mutating func refusePage() {
        if self.page != nil { self.status = .waiting }
    }

    mutating func searchAtOnce() {
        self.lastRequest = -.infinity
        self.searchingSince = nil
    }

    func sharingPrograms(among applications: [MeetingApplicationIdentity]) -> [MeetingVideoSharingProgram] {
        applications.compactMap { application in
            guard let processID = application.processID, let title = self.sharingFrameTitle(of: application.bundleIdentifier) else { return nil }
            return .init(processID: processID, bundleIdentifier: application.bundleIdentifier, frameTitle: title)
        }
    }

    /// Only the program of the call window once it is found.
    func candidates(among owners: @autoclosure () -> [MeetingProcessOwner]) -> [MeetingApplicationIdentity] {
        if let window = self.window {
            return [.init(bundleIdentifier: window.bundleIdentifier, processID: window.processID, displayName: window.bundleIdentifier)]
        }
        let allowed = owners().filter { self.allows($0.bundleIdentifier) || self.allowsPage($0.bundleIdentifier) }
        var selected: [MeetingProcessOwner] = []
        if let application = self.application, application.capturesAllInstances != true {
            selected = allowed.filter { $0.processID == application.processID }
        }
        // Audio capture also rebinds to the same program after its selected process exits.
        return (selected.isEmpty ? allowed : selected).map {
            .init(bundleIdentifier: $0.bundleIdentifier, processID: $0.processID, displayName: $0.bundleIdentifier)
        }
    }

    func hint(in application: MeetingApplicationIdentity) -> UInt32? {
        application.processID == self.application?.processID ? self.hintedWindowID : nil
    }

    mutating func waitsForHint() -> Bool {
        guard self.hintWaits > 0 else { return false }
        self.hintWaits -= 1
        return true
    }

    /// The chosen window was read and shows no phase of a call. Only a call in another window makes this a loss.
    func lostCall(in rows: [MeetingCommunicationObservation]) -> Bool {
        guard let window = self.window, self.page == nil else { return false }
        let own = rows.filter { self.shows(window, $0) }
        return !own.isEmpty && own.allSatisfy { $0.evidence.callState == .indeterminate }
    }

    /// The page reader misses a button that the page has turned into another one.
    private func lostLeaveButton(in rows: [MeetingCommunicationObservation]) -> Bool {
        guard self.isPageShown, let page = self.page, let moduleID = self.pageModuleID,
              self.modules.registration(id: moduleID)?.callPageEndsWithLeaveButton == true else { return false }
        return rows.contains { self.shows(page.window, $0) && $0.evidence.callState == .indeterminate }
    }

    /// The windows of a program that can be read one by one. Nil when only a reading of all of them can tell them apart:
    /// the reader finds a window by its frame, and among several with one frame by its title.
    static func separateWindows(_ windows: [MeetingVideoListedWindow]) -> [UInt32]? {
        let ordinary = windows.filter { $0.layer == 0 }
        let large = ordinary.filter { $0.frame.width >= 200 && $0.frame.height >= 150 }
        guard (1...16).contains(large.count) else { return nil }
        for window in large {
            let alike = ordinary.filter {
                abs($0.frame.minX - window.frame.minX) <= 4 && abs($0.frame.minY - window.frame.minY) <= 4
                    && abs($0.frame.width - window.frame.width) <= 4 && abs($0.frame.height - window.frame.height) <= 4
            }
            guard alike.count == 1 || (window.title?.isEmpty == false && alike.filter { $0.title == window.title }.count == 1) else { return nil }
        }
        return large.map(\.window.windowID)
    }

    /// False means that the hinted window shows no call and is not asked first again.
    mutating func confirmsHint(_ rows: [MeetingCommunicationObservation]) -> Bool {
        if rows.contains(where: self.isRecordableCall) { return true }
        self.hintedWindowID = nil
        return false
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
                if rows.contains(where: { self.shows(window, $0) && [.ended, .prejoin, .ringing].contains($0.evidence.callState) }) || self.lostLeaveButton(in: rows) {
                    self.status = .waiting
                } else if let page = self.page, !self.isPageShown {
                    let calls = rows.filter(self.isRecordableCall)
                    if calls.count == 1, let found = self.page(of: calls[0]), found.document == page.document, !found.isSamePage(as: page) {
                        self.status = .source(.page(found))
                        self.pageModuleID = calls[0].evidence.moduleID
                        self.isPageShown = true
                    }
                } else if self.lostCall(in: rows) {
                    let calls = rows.filter { self.isRecordableCall($0) && $0.snapshot.processID == window.processID }
                    if calls.count == 1 { self.status = .source(.window(Self.window(of: calls[0]))) }
                }
            } else {
                let calls = rows.filter(self.isRecordableCall)
                let call = calls.count == 1 ? calls[0] : calls.first(where: self.isHinted)
                self.status = call.map { .source(self.source(of: $0)) } ?? .waiting
                self.pageModuleID = call?.evidence.moduleID
                self.isPageShown = true
            }
        }
        if !self.isSearching { self.searchingSince = nil } else if wasDenied { self.searchingSince = self.lastRequest }
    }

    private func sharingFrameTitle(of bundleIdentifier: String) -> String? {
        guard self.allows(bundleIdentifier) else { return nil }
        return self.modules.registrations.first { self.allows($0.module.descriptor.id, bundleIdentifier) }?.sharingFrameTitle
    }

    private func allows(_ bundleIdentifier: String) -> Bool {
        guard self.application == nil || self.application?.bundleIdentifier == bundleIdentifier else { return false }
        return self.modules.registry.candidates(bundleIdentifier: bundleIdentifier).contains {
            self.allows($0.descriptor.id, bundleIdentifier)
        }
    }

    func allowsPage(_ bundleIdentifier: String) -> Bool {
        guard self.application == nil || self.application?.bundleIdentifier == bundleIdentifier else { return false }
        return self.modules.registry.candidates(bundleIdentifier: bundleIdentifier).contains {
            self.allowsPage($0.descriptor.id, bundleIdentifier)
        }
    }

    private func allowsPage(_ moduleID: String, _ bundleIdentifier: String) -> Bool {
        guard let registration = self.modules.registration(id: moduleID) else { return false }
        return registration.allowsCallPageVideo && registration.callPageVideoBrowsers.contains { $0.bundleIdentifier == bundleIdentifier }
    }

    private func allows(_ moduleID: String, _ bundleIdentifier: String) -> Bool {
        guard let registration = self.modules.registration(id: moduleID) else { return false }
        return registration.allowsCallWindowVideo && registration.module.descriptor.nativeBundleIdentifiers.contains(bundleIdentifier)
    }

    private func isRecordableCall(_ row: MeetingCommunicationObservation) -> Bool {
        [.inCall, .onHold].contains(row.evidence.callState) && (self.isNativeCall(row) || self.page(of: row) != nil)
    }

    private func isNativeCall(_ row: MeetingCommunicationObservation) -> Bool {
        self.allows(row.snapshot.bundleIdentifier) && self.allows(row.evidence.moduleID, row.snapshot.bundleIdentifier)
    }

    private func page(of row: MeetingCommunicationObservation) -> MeetingCallPage? {
        guard self.allowsPage(row.snapshot.bundleIdentifier), self.allowsPage(row.evidence.moduleID, row.snapshot.bundleIdentifier),
              let document = row.snapshot.documentURL, let version = row.documentVersion else { return nil }
        return .init(window: Self.window(of: row), document: document, version: version)
    }

    private func source(of row: MeetingCommunicationObservation) -> MeetingVideoSource {
        self.page(of: row).map(MeetingVideoSource.page) ?? .window(Self.window(of: row))
    }

    /// Of an app only: two calls in windows of a browser wait.
    private func isHinted(_ row: MeetingCommunicationObservation) -> Bool {
        self.page(of: row) == nil && row.snapshot.windowID == self.hintedWindowID && row.snapshot.processID == self.application?.processID
    }

    private static func window(of row: MeetingCommunicationObservation) -> MeetingCallWindow {
        .init(windowID: row.snapshot.windowID, processID: row.snapshot.processID, bundleIdentifier: row.snapshot.bundleIdentifier)
    }

    private func shows(_ window: MeetingCallWindow, _ row: MeetingCommunicationObservation) -> Bool {
        Self.window(of: row) == window && (self.page == nil || self.page?.document == row.snapshot.documentURL)
    }
}
