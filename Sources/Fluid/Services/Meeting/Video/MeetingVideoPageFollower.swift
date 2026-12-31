import ApplicationServices
import CoreMedia
import Foundation

@MainActor
protocol MeetingCallPageWatching: AnyObject {
    /// `installed` comes later with the outcome. A program that cannot be watched changes unseen.
    func observe(processID: Int32?, installed: @escaping @MainActor (Bool) -> Void, changed: @escaping @MainActor (String) -> Void)
    func stop()
}

extension MeetingPendingJoinFocus: MeetingCallPageWatching {}

/// Whoever captures the page: takes what is known of it and says how often it has to be known.
nonisolated protocol MeetingCallPageUser: AnyObject, Sendable {
    var needsPageChecks: Bool { get }
    func pageChanged(at time: CMTime, isTitle: Bool)
    func pageChecked(_ check: MeetingCallPageCheck)
    func sharingChecked(_ check: MeetingCallPageCheck)
    func sharingChanged(at time: CMTime, isTitle: Bool)
}

/// Follows one page while it is recorded. The ticks come from `MeetingCallObservationService`, the rest from the browser itself.
@MainActor
final class MeetingVideoPageFollower {
    let page: MeetingCallPage
    private(set) var isWatched = false
    private(set) var check: Task<Void, Never>?
    private let sources: MeetingVideoWindowSources
    private let watch: any MeetingCallPageWatching
    private let onWatched: @MainActor (Bool) -> Void
    private let onCheck: @MainActor (MeetingCallPageCheck) -> Void
    private let onChange: @MainActor (CMTime, _ isTitle: Bool) -> Void
    private static let mostUrgentChecks = 10
    private var urgentChecks: [CMTime] = []
    private var isCheckedAgain = false
    private var isUnanswered = false
    private var stopped = false

    init(
        page: MeetingCallPage,
        sources: MeetingVideoWindowSources,
        onWatched: @escaping @MainActor (Bool) -> Void,
        onChange: @escaping @MainActor (CMTime, _ isTitle: Bool) -> Void,
        onCheck: @escaping @MainActor (MeetingCallPageCheck) -> Void
    ) {
        self.page = page
        self.sources = sources
        self.watch = sources.watchBrowser(page)
        self.onWatched = onWatched
        self.onChange = onChange
        self.onCheck = onCheck
    }

    func start() {
        self.watch.observe(
            processID: self.page.window.processID,
            installed: { [weak self] isWatched in
                guard let self, !self.stopped else { return }
                self.isWatched = isWatched
                self.onWatched(isWatched)
            },
            changed: { [weak self] name in
                guard let self, !self.stopped, self.isWatched else { return }
                self.onChange(self.sources.now(), name == kAXTitleChangedNotification as String)
                self.checkNow(isUrgent: true)
            }
        )
    }

    func stop() {
        self.stopped = true
        self.watch.stop()
    }

    /// An urgent check begins after what asked for it, so one that already runs does not count.
    func checkNow(isUrgent: Bool = false) {
        guard !self.stopped, self.isWatched else { return }
        if isUrgent {
            guard self.admitsUrgentCheck() else { return }
            guard self.check == nil else {
                self.isCheckedAgain = true
                return
            }
        }
        guard self.check == nil else { return }
        self.check = Task { [weak self, sources, page] in
            let check = await withCheckedContinuation { continuation in
                sources.reader.readPage(page, now: sources.now) { continuation.resume(returning: $0) }
            }
            self?.finish(check)
        }
    }

    /// In one second. A page that renames itself without end is then checked by the schedule alone, which can only lose pictures.
    private func admitsUrgentCheck() -> Bool {
        let now = self.sources.now()
        self.urgentChecks.removeAll { (now - $0).seconds >= 1 }
        guard self.urgentChecks.count < Self.mostUrgentChecks else { return false }
        self.urgentChecks.append(now)
        return true
    }

    private func finish(_ check: MeetingCallPageCheck) {
        self.check = nil
        guard !self.stopped else { return }
        self.onCheck(check)
        let isFirstSilence = check.reading == .unanswered && !self.isUnanswered
        self.isUnanswered = check.reading == .unanswered
        if self.isCheckedAgain || isFirstSilence {
            self.isCheckedAgain = false
            self.checkNow()
        }
    }
}
