import ApplicationServices
import Foundation
import PichiCallObservation

nonisolated extension MeetingCommunicationAXProbe {
    /// The shared reader refuses a third request. Video must never take a place from the microphone there.
    static let callWindow = MeetingCommunicationAXProbe()
}

nonisolated struct MeetingVideoWindowSources: Sendable {
    var modules = MeetingCommunicationModuleHost.snapshot
    var reader: any MeetingCommunicationObservationReading = MeetingCommunicationAXProbe.callWindow
    var clearReader: @Sendable () -> Void = { MeetingCommunicationAXProbe.callWindow.invalidate() }
    var runningOwners: @Sendable () -> [MeetingProcessOwner] = CoreAudioProcessActivityProvider.runningOwners
    var windowExists: @Sendable (MeetingVideoWindow) -> Bool? = Self.windowExists
    var isOnScreen: @Sendable (MeetingVideoWindow) -> Bool? = MeetingVideoScreenReading.isOnScreen
    var listWindows: @Sendable () -> [MeetingVideoListedWindow]? = MeetingVideoScreenReading.windows
    var listMonitors: @Sendable () -> [MeetingVideoMonitor]? = MeetingVideoScreenReading.monitors
    var accessibilityTrusted: @Sendable () -> Bool = { AXIsProcessTrusted() }

    /// Nil when the system gave no answer. A list request for one window omits minimized and hidden windows, a description does not.
    static func windowExists(_ window: MeetingVideoWindow) -> Bool? {
        guard let rows = MeetingVideoScreenReading.description(of: window) else { return nil }
        return rows.contains { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == window.processID }
    }
}

/// Reports the window of the recorded call, or what is shared while that window is hidden. `MeetingCallObservationService` owns the schedule.
@MainActor
final class MeetingVideoWindowObservation {
    private enum Lookup {
        case read([MeetingApplicationIdentity])
        case answered(MeetingVideoWindowSelector.Answer)
    }

    private let service: MeetingCallObservationService
    private let sources: MeetingVideoWindowSources
    private let onChange: @MainActor (MeetingVideoWindowStatus) -> Void
    private var selector: MeetingVideoWindowSelector
    /// Nil while the call window itself is recorded.
    private var sharedSource: MeetingVideoSource?
    private var lastSharingCheck = -Double.infinity
    private var stopped = false

    init(
        service: MeetingCallObservationService? = nil,
        application: MeetingApplicationIdentity?,
        sources: MeetingVideoWindowSources = .init(),
        onChange: @escaping @MainActor (MeetingVideoWindowStatus) -> Void
    ) {
        self.service = service ?? .shared
        self.sources = sources
        self.onChange = onChange
        self.selector = .init(application: application, modules: sources.modules)
    }

    var status: MeetingVideoWindowStatus { self.sharedSource.map(MeetingVideoWindowStatus.source) ?? self.selector.status }

    func start() {
        guard !self.stopped, self.selector.canFindWindow else { return }
        self.service.attachVideoWindow(self)
    }

    func stop() {
        guard !self.stopped else { return }
        self.stopped = true
        self.service.detachVideoWindow(self)
        self.sources.clearReader()
    }

    func isDue(at uptime: TimeInterval) -> Bool {
        !self.stopped && (self.selector.isDue(at: uptime) || self.isSharingCheckDue(at: uptime))
    }

    /// Sharing goes first: reading the buttons can be slow.
    func poll(at uptime: TimeInterval) async {
        if !self.stopped, self.isSharingCheckDue(at: uptime) { await self.checkSharing(at: uptime) }
        guard !self.stopped, self.selector.isDue(at: uptime) else { return }
        self.selector.begin(at: uptime)
        let answer = await self.read()
        guard !self.stopped else { return }
        self.update {
            self.selector.accept(answer)
            if self.selector.window == nil { self.sharedSource = nil }
        }
    }

    private func isSharingCheckDue(at uptime: TimeInterval) -> Bool {
        uptime - self.lastSharingCheck >= 1 && self.selector.sharingFrameTitle != nil
    }

    private func checkSharing(at uptime: TimeInterval) async {
        guard let callWindow = self.selector.window, let frameTitle = self.selector.sharingFrameTitle else { return }
        self.lastSharingCheck = uptime
        let sources = self.sources, callSource = MeetingVideoSource.window(callWindow), current = self.sharedSource ?? callSource
        let source = await Task.detached(priority: .utility) { () -> MeetingVideoSource in
            guard sources.isOnScreen(callWindow) == false,
                  let windows = sources.listWindows(), let monitors = sources.listMonitors() else { return callSource }
            return MeetingVideoShareSelector.source(
                callWindow: callWindow,
                current: current,
                sharingFrameTitle: frameTitle,
                windows: windows,
                monitors: monitors
            )
        }.value
        guard !self.stopped else { return }
        self.update { self.sharedSource = source == callSource ? nil : source }
    }

    private func update(_ change: () -> Void) {
        let previous = self.status
        change()
        if self.status != previous { self.onChange(self.status) }
    }

    private func read() async -> MeetingVideoWindowSelector.Answer {
        let sources = self.sources, selector = self.selector
        let lookup = await Task.detached(priority: .utility) { () -> Lookup in
            guard sources.accessibilityTrusted() else { return .answered(.accessibilityDenied) }
            guard let window = selector.window else { return .read(selector.candidates(among: sources.runningOwners())) }
            guard sources.windowExists(window) != false else { return .answered(.windowGone) }
            return .read([.init(bundleIdentifier: window.bundleIdentifier, processID: window.processID, displayName: window.bundleIdentifier)])
        }.value
        switch lookup {
        case let .answered(answer): return answer
        case let .read(applications):
            var rows: [MeetingCommunicationObservation] = []
            for application in applications {
                guard !self.stopped, let found = await self.rows(of: application, windowID: selector.window?.windowID) else { return .unknown }
                rows += found
            }
            return .rows(rows)
        }
    }

    private func rows(of application: MeetingApplicationIdentity, windowID: UInt32?) async -> [MeetingCommunicationObservation]? {
        await withCheckedContinuation { continuation in
            self.sources.reader.request(
                application: application,
                boundWindowID: windowID,
                boundDocument: nil,
                allowFocusedBrowserWindow: false,
                modules: self.sources.modules
            ) { rows in
                continuation.resume(returning: rows?.filter {
                    $0.snapshot.processID == application.processID && $0.snapshot.bundleIdentifier == application.bundleIdentifier
                })
            }
        }
    }
}
