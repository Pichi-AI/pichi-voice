import ApplicationServices
import CoreMedia
import Foundation
import PichiCallObservation

nonisolated extension MeetingCommunicationAXProbe {
    /// The shared reader refuses a third request. Video must never take a place from the microphone there.
    static let callWindow = MeetingCommunicationAXProbe(comparesAllWindows: true)
}

nonisolated struct MeetingVideoWindowSources: Sendable {
    var modules = MeetingCommunicationModuleHost.snapshot
    var reader: any MeetingCommunicationObservationReading = MeetingCommunicationAXProbe.callWindow
    var clearReader: @Sendable () -> Void = { MeetingCommunicationAXProbe.callWindow.invalidate() }
    var runningOwners: @Sendable () -> [MeetingProcessOwner] = CoreAudioProcessActivityProvider.runningOwners
    var windowExists: @Sendable (MeetingCallWindow) -> Bool? = Self.windowExists
    var isOnScreen: @Sendable (MeetingCallWindow) -> Bool? = MeetingVideoScreenReading.isOnScreen
    var listWindows: @Sendable () -> [MeetingVideoListedWindow]? = MeetingVideoScreenReading.windows
    var listProgramWindows: @Sendable (Int32) -> [MeetingVideoListedWindow]? = MeetingVideoScreenReading.windows(ofProcess:)
    var listMonitors: @Sendable () -> [MeetingVideoMonitor]? = MeetingVideoScreenReading.monitors
    var accessibilityTrusted: @Sendable () -> Bool = { AXIsProcessTrusted() }
    var systemVersion: @Sendable () -> Int = { ProcessInfo.processInfo.operatingSystemVersion.majorVersion }
    var watchBrowser: @MainActor @Sendable (MeetingCallPage) -> any MeetingCallPageWatching = { page in
        MeetingPendingJoinFocus.forCallPage { MeetingCommunicationAXProbe.callWindow.window(of: page) }
    }
    var now: @Sendable () -> CMTime = { CMClockGetTime(CMClockGetHostTimeClock()) }

    /// Nil when the system gave no answer. A list request for one window omits minimized and hidden windows, a description does not.
    static func windowExists(_ window: MeetingCallWindow) -> Bool? {
        guard let rows = MeetingVideoScreenReading.description(of: window) else { return nil }
        return rows.contains { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == window.processID }
    }
}

/// Reports the window of the recorded call, or what is shared while that window is hidden or not found. `MeetingCallObservationService` owns the schedule.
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
    private var browserSharing = MeetingVideoBrowserShareSelector()
    /// Nil while the call window itself is recorded.
    private var sharedSource: MeetingVideoSource?
    private var lastSharingCheck = -Double.infinity
    private var stopped = false
    private var page: MeetingVideoPageFollower?
    private var reported: MeetingVideoWindowStatus
    private var lastPagePoll = -Double.infinity
    private var sharingCheck: Task<Void, Never>?
    private var lastPageSharingPoll = -Double.infinity
    weak var pageUser: (any MeetingCallPageUser)?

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
        self.reported = self.selector.status
    }

    var status: MeetingVideoWindowStatus {
        if let sharedSource { return self.selector.page == nil ? .shared(sharedSource) : .sharedFromPage(sharedSource) }
        return self.selector.page != nil && self.page?.isWatched != true ? .waiting : self.selector.status
    }

    var pageChecks: [Task<Void, Never>] { [self.page?.check, self.sharingCheck].compactMap(\.self) }

    var pageInterval: TimeInterval? {
        guard self.page?.isWatched == true else { return nil }
        return (self.selector.isPageShown || self.sharedSource != nil) && self.pageUser?.needsPageChecks == true ? 0.25 : 1
    }

    func start() {
        guard !self.stopped, self.selector.canFindWindow else { return }
        self.service.attachVideoWindow(self)
    }

    func stop() {
        guard !self.stopped else { return }
        self.stopped = true
        self.page?.stop()
        self.service.detachVideoWindow(self)
        self.sources.clearReader()
    }

    func isDue(at uptime: TimeInterval) -> Bool {
        !self.stopped && (self.selector.isDue(at: uptime) || self.isSharingCheckDue(at: uptime))
    }

    /// The microphone sets a faster schedule, so a page whose pictures do not wait is checked less often than it ticks.
    func pollPage(at uptime: TimeInterval) {
        guard let interval = self.pageInterval else { return }
        let isOften = interval < 1, isSharing = self.sharedSource != nil
        if isOften && !isSharing || uptime - self.lastPagePoll >= 1 {
            self.lastPagePoll = uptime
            self.page?.checkNow()
        }
        if isOften && isSharing || uptime - self.lastPageSharingPoll >= 1, self.sharingCheck == nil,
           let page = self.selector.page, let signs = self.selector.sharingSigns {
            self.lastPageSharingPoll = uptime
            self.sharingCheck = Task { [weak self] in
                await self?.checkSharing(from: page, signs, at: uptime)
                self?.sharingCheck = nil
            }
        }
    }

    nonisolated func pageNeedsChecks() {
        Task { @MainActor in
            self.page?.checkNow()
            self.service.videoPageIntervalChanged(of: self)
        }
    }

    /// Sharing goes first: reading the buttons can be slow.
    func poll(at uptime: TimeInterval) async {
        var begunSharing: MeetingVideoSource?
        if !self.stopped, self.isSharingCheckDue(at: uptime) { begunSharing = await self.checkSharing(at: uptime) }
        guard !self.stopped, self.selector.isDue(at: uptime) else { return }
        self.selector.begin(at: uptime)
        let hadWindow = self.selector.window != nil, answer = await self.read()
        guard !self.stopped else { return }
        self.update {
            self.selector.accept(answer)
            guard self.selector.window == nil else { return }
            if hadWindow || self.selector.status == .accessibilityDenied {
                self.sharedSource = nil
            } else if let begunSharing {
                self.sharedSource = begunSharing
            }
        }
    }

    private func isSharingCheckDue(at uptime: TimeInterval) -> Bool {
        uptime - self.lastSharingCheck >= 1 && self.selector.canFollowSharing
    }

    /// Returns what is shared only when the call window has to be searched before it: the window can be on screen and not found yet.
    private func checkSharing(at uptime: TimeInterval) async -> MeetingVideoSource? {
        self.lastSharingCheck = uptime
        let sources = self.sources, selector = self.selector, current = self.sharedSource
        let source = await Task.detached(priority: .utility) { () -> MeetingVideoSource? in
            if let callWindow = selector.window {
                guard sources.isOnScreen(callWindow) == false else { return nil }
            } else {
                guard sources.accessibilityTrusted() else { return nil }
            }
            let programs = selector.sharingPrograms(among: selector.candidates(among: sources.runningOwners()))
            guard !programs.isEmpty, let windows = sources.listWindows(), let monitors = sources.listMonitors() else { return nil }
            return MeetingVideoShareSelector.source(
                callWindow: selector.window,
                programs: programs,
                current: current,
                windows: windows,
                monitors: monitors
            )
        }.value
        guard !self.stopped else { return nil }
        if self.selector.window == nil, (source == nil) != (current == nil) {
            self.selector.searchAtOnce()
            if source != nil { return source }
        }
        self.update { self.sharedSource = source }
        return nil
    }

    /// The page stays in its window while it shares, so what it shares goes before it.
    private func checkSharing(from page: MeetingCallPage, _ signs: MeetingBrowserSharingSigns, at uptime: TimeInterval) async {
        let sources = self.sources
        let (moment, begunAt, endedAt) = await Task.detached(priority: .userInitiated) { () -> (MeetingVideoBrowserShareSelector.Moment?, CMTime, CMTime) in
            let begunAt = sources.now()
            guard let windows = sources.listWindows(), let monitors = sources.listMonitors() else { return (nil, begunAt, sources.now()) }
            return (.init(uptime: uptime, windows: windows, monitors: monitors, systemVersion: sources.systemVersion()), begunAt, sources.now())
        }.value
        guard !self.stopped, self.selector.page == page else { return }
        if let moment {
            self.update { self.sharedSource = self.browserSharing.source(page: page, signs: signs, current: self.sharedSource, at: moment) }
        }
        guard self.sharedSource != nil else { return }
        self.pageUser?.sharingChecked(.init(reading: moment == nil ? .unanswered : .stillShared, begunAt: begunAt, endedAt: endedAt))
        self.service.videoPageIntervalChanged(of: self)
    }

    private func update(_ change: () -> Void) {
        change()
        if self.selector.page != self.page?.page {
            self.page?.stop()
            self.page = self.selector.page.map(self.follower)
            self.page?.start()
        }
        self.report()
    }

    private func report() {
        guard self.status != self.reported else { return }
        self.reported = self.status
        self.onChange(self.reported)
    }

    private func follower(of page: MeetingCallPage) -> MeetingVideoPageFollower {
        .init(
            page: page,
            sources: self.sources,
            onWatched: { [weak self] isWatched in
                guard let self else { return }
                if isWatched {
                    self.report()
                    self.pageNeedsChecks()
                } else {
                    self.update {
                        self.selector.refusePage()
                        self.sharedSource = nil
                    }
                }
            },
            onChange: { [weak self] in self?.pageUser?.pageChanged(at: $0, isTitle: $1) },
            onCheck: { [weak self] check in
                guard let self else { return }
                if check.reading != .unanswered { self.selector.notePage(isShown: check.reading != .elsewhere) }
                self.pageUser?.pageChecked(check)
                self.service.videoPageIntervalChanged(of: self)
            }
        )
    }

    private func read() async -> MeetingVideoWindowSelector.Answer {
        let sources = self.sources, selector = self.selector
        let lookup = await Task.detached(priority: .utility) { () -> Lookup in
            guard sources.accessibilityTrusted() else { return .answered(.accessibilityDenied) }
            if let window = selector.window, sources.windowExists(window) == false { return .answered(.windowGone) }
            return .read(selector.candidates(among: sources.runningOwners()))
        }.value
        switch lookup {
        case let .answered(answer): return answer
        case let .read(applications):
            var rows: [MeetingCommunicationObservation] = []
            for application in applications {
                guard let found = await self.rows(of: application, window: selector.window) else {
                    // A silent browser must not hide the call of an app.
                    if !self.stopped, selector.window == nil, selector.allowsPage(application.bundleIdentifier) { continue }
                    return .unknown
                }
                rows += found
            }
            return .rows(rows)
        }
    }

    /// While the call window is unknown, each window is a reading of its own: a heavy one must not use up the limits of the others.
    private func rows(of application: MeetingApplicationIdentity, window: MeetingCallWindow?) async -> [MeetingCommunicationObservation]? {
        if let window {
            guard let found = await self.rows(of: application, windowID: window.windowID) else { return nil }
            guard self.selector.lostCall(in: found), let others = await self.separateWindows(of: application) else { return found }
            return await self.rows(of: application, windowIDs: others.filter { $0 != window.windowID }).map { found + $0 } ?? found
        }
        if self.selector.allowsPage(application.bundleIdentifier) { return await self.rows(of: application, windowID: nil) }
        let separate = await self.separateWindows(of: application)
        guard !self.stopped else { return nil }
        guard var windowIDs = separate else { return await self.rows(of: application, windowID: nil) }
        var answered: [MeetingCommunicationObservation]?
        if let hint = self.selector.hint(in: application) {
            if let index = windowIDs.firstIndex(of: hint) {
                windowIDs.remove(at: index)
                answered = await self.rows(of: application, windowID: hint)
                if answered == nil, self.selector.waitsForHint() { return nil }
                if let answered, self.selector.confirmsHint(answered) { return answered }
            } else {
                _ = self.selector.confirmsHint([])
            }
        }
        guard let others = await self.rows(of: application, windowIDs: windowIDs) else { return answered }
        return (answered ?? []) + others
    }

    private func separateWindows(of application: MeetingApplicationIdentity) async -> [UInt32]? {
        let list = self.sources.listProgramWindows, processID = application.processID
        return await Task.detached(priority: .utility) {
            processID.flatMap(list).flatMap(MeetingVideoWindowSelector.separateWindows)
        }.value
    }

    /// Nil when none of the windows gives an answer.
    private func rows(of application: MeetingApplicationIdentity, windowIDs: [UInt32]) async -> [MeetingCommunicationObservation]? {
        var answered: [MeetingCommunicationObservation]?
        for windowID in windowIDs {
            guard !self.stopped else { return nil }
            if let found = await self.rows(of: application, windowID: windowID) { answered = (answered ?? []) + found }
        }
        return answered
    }

    private func rows(of application: MeetingApplicationIdentity, windowID: UInt32?) async -> [MeetingCommunicationObservation]? {
        let searchesPages = self.selector.allowsPage(application.bundleIdentifier) && (self.selector.page == nil || !self.selector.isPageShown)
        return await withCheckedContinuation { continuation in
            let answer = { @Sendable (rows: [MeetingCommunicationObservation]?) in
                continuation.resume(returning: rows?.filter {
                    $0.snapshot.processID == application.processID && $0.snapshot.bundleIdentifier == application.bundleIdentifier
                })
            }
            if searchesPages {
                self.sources.reader.requestCallWindows(application: application, modules: self.sources.modules, completion: answer)
                return
            }
            self.sources.reader.request(
                application: application,
                boundWindowID: windowID,
                boundDocument: self.selector.page?.document,
                allowFocusedBrowserWindow: false,
                modules: self.sources.modules,
                completion: answer
            )
        }
    }
}
