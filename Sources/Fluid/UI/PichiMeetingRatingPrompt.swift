import AppKit
import Combine
import SwiftUI

/// The rating state of a meeting, shared by its row and the floating question while either is on screen.
@MainActor
enum PichiMeetingRatingModels {
    private static let live = NSMapTable<NSUUID, PichiMeetingRatingModel>.strongToWeakObjects()

    static func model(for session: MeetingSession) -> PichiMeetingRatingModel {
        self.model(for: session) { PichiMeetingRatingModel(session: $0) }
    }

    static func model(for session: MeetingSession, make: (MeetingSession) -> PichiMeetingRatingModel) -> PichiMeetingRatingModel {
        // A hidden model may predate the end of processing, so it is never reused.
        if let model = self.live.object(forKey: session.id as NSUUID), model.phase != .hidden { return model }
        let model = make(session)
        self.live.setObject(model, forKey: session.id as NSUUID)
        return model
    }
}

/// Recognizes the first finished transcript of a recording made in this launch. Retries of older meetings never count.
struct PichiMeetingRatingTrigger {
    private var recordedID: MeetingSessionID?

    mutating func finishedRecording(_ state: MeetingCoordinatorState) -> MeetingSessionID? {
        switch state {
        case let .recording(id), let .recordingDegraded(id):
            self.recordedID = id
            return nil
        case .preparing, .stopping, .processing:
            return nil
        case let .completed(id):
            defer { self.recordedID = nil }
            return self.recordedID == id ? id : nil
        case .idle, .interrupted, .failed:
            self.recordedID = nil
            return nil
        }
    }
}

/// Floating question about a meeting whose transcript has just become ready. Closing it without an answer
/// leaves the row on the meeting's page.
@MainActor
final class PichiMeetingRatingPromptController: ObservableObject {
    static let shared = PichiMeetingRatingPromptController()
    static let maximumProcessingTime: TimeInterval = 600
    static let width: CGFloat = 420

    /// Brings the main window forward with the page of the recording.
    var onOpenRecording: ((MeetingSessionID) -> Void)?

    @Published private(set) var isPresented = false
    private(set) var model: PichiMeetingRatingModel?
    private(set) var panel: MeetingFloatingCaptionsPanel?

    private let makeModel: @MainActor (MeetingSession) -> PichiMeetingRatingModel
    private let isScreenBusy: @MainActor () async -> Bool
    private let isMainWindowInUse: @MainActor () -> Bool
    private let autoDismissDelay: Duration
    private let thanksDelay: Duration
    private let now: () -> Date
    private var trigger = PichiMeetingRatingTrigger()
    private var sessionID: MeetingSessionID?
    private var visibleRows: Set<MeetingSessionID> = []
    private var isHovered = false
    private var presentTask: Task<Void, Never>?
    private var closeTask: Task<Void, Never>?
    private var modelSubscription: AnyCancellable?
    private var stateSubscription: AnyCancellable?
    private var profileSubscription: AnyCancellable?

    init(
        makeModel: @escaping @MainActor (MeetingSession) -> PichiMeetingRatingModel = { PichiMeetingRatingModels.model(for: $0) },
        isScreenBusy: @escaping @MainActor () async -> Bool = { await PichiMeetingRatingPromptController.systemScreenIsBusy() },
        isMainWindowInUse: @escaping @MainActor () -> Bool = { NSApp.isActive && NSApp.keyWindow.map(MainWindowIdentity.matches) == true },
        autoDismissDelay: Duration = .seconds(20),
        thanksDelay: Duration = .seconds(2),
        now: @escaping () -> Date = Date.init
    ) {
        self.makeModel = makeModel
        self.isScreenBusy = isScreenBusy
        self.isMainWindowInUse = isMainWindowInUse
        self.autoDismissDelay = autoDismissDelay
        self.thanksDelay = thanksDelay
        self.now = now
        self.profileSubscription = NotificationCenter.default.publisher(for: PrivateProfileService.willConceal)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.hide() }
            }
    }

    /// `showPage` brings the main window forward on the meeting page, which is then asked for the recording.
    func connectRecordingPage(_ showPage: @escaping @MainActor () -> Void) {
        self.onOpenRecording = { id in
            showPage()
            AppNavigationRouter.shared.request(.meeting(id))
        }
    }

    func observe(_ coordinator: MeetingSessionCoordinator) {
        self.stateSubscription = coordinator.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak coordinator] _ in
                guard let coordinator else { return }
                self?.stateChanged(coordinator.state, completed: coordinator.latestCompletedSession)
            }
    }

    func stateChanged(_ state: MeetingCoordinatorState, completed: MeetingSession?) {
        switch state {
        case .preparing, .recording, .recordingDegraded: self.hide()
        case .idle, .stopping, .processing, .completed, .interrupted, .failed: break
        }
        guard let id = self.trigger.finishedRecording(state),
              let session = completed, session.id == id, !session.isLocalContentConcealed,
              let endedAt = session.endedAt, self.now().timeIntervalSince(endedAt) <= Self.maximumProcessingTime else { return }
        self.presentTask?.cancel()
        self.presentTask = Task { [weak self] in
            guard let self, await !self.isScreenBusy(), !Task.isCancelled else { return }
            self.present(session)
        }
    }

    private func present(_ session: MeetingSession) {
        guard PrivateProfileStorage.acceptsNewWork, PrivateProfileService.shared.isPrivateDataVisible, !self.isRowInUse(session.id) else { return }
        let model = self.makeModel(session)
        guard model.phase == .asking else { return }
        self.hide()
        self.sessionID = session.id
        self.model = model
        let content = AnyView(
            AdaptiveAppTheme(accent: SettingsStore.shared.accentColor) {
                PichiMeetingRatingPromptContent(controller: self, model: model)
                    .environment(\.locale, AppLocalization.locale)
            }
        )
        let panel = MeetingFloatingPanelFactory.make(
            size: NSSize(width: Self.width, height: 120),
            resizable: false,
            content: content,
            allowsKeyboardFocus: true
        )
        panel.hasShadow = true
        self.panel = panel
        if let visible = (OverlayScreenResolver.screenForCurrentPointer() ?? NSScreen.main)?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: visible.midX - Self.width / 2, y: visible.maxY - 12))
        }
        self.fitPanel()
        self.isPresented = true
        panel.orderFrontRegardless()
        // objectWillChange fires before the change, so the new state is read on the next turn.
        self.modelSubscription = model.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.modelChanged() }
        self.scheduleAutoDismiss()
    }

    func hide() {
        self.presentTask?.cancel()
        self.presentTask = nil
        self.closeTask?.cancel()
        self.closeTask = nil
        self.modelSubscription = nil
        self.panel?.orderOut(nil)
        self.panel?.contentView = nil
        self.panel = nil
        self.model = nil
        self.sessionID = nil
        self.isHovered = false
        if self.isPresented { self.isPresented = false }
    }

    func openRecording() {
        guard let id = self.sessionID else { return }
        self.hide()
        self.onOpenRecording?(id)
    }

    func setHovered(_ hovered: Bool) {
        self.isHovered = hovered
        self.scheduleAutoDismiss()
    }

    func rowAppeared(_ id: MeetingSessionID) {
        self.visibleRows.insert(id)
        if self.sessionID == id, self.isRowInUse(id) { self.hide() }
    }

    func rowDisappeared(_ id: MeetingSessionID) { self.visibleRows.remove(id) }

    private func isRowInUse(_ id: MeetingSessionID) -> Bool { self.visibleRows.contains(id) && self.isMainWindowInUse() }

    private func modelChanged() {
        guard let model = self.model else { return }
        switch model.phase {
        case .hidden: self.hide()
        case .asking:
            self.scheduleAutoDismiss()
            self.fitPanel()
        case .thanked:
            self.fitPanel()
            self.close(after: self.thanksDelay)
        }
    }

    /// A chosen rating or the pointer over the question keeps it open.
    private func scheduleAutoDismiss() {
        guard let model = self.model, model.phase == .asking else { return }
        self.closeTask?.cancel()
        self.closeTask = nil
        guard model.rating == nil, !self.isHovered else { return }
        self.close(after: self.autoDismissDelay)
    }

    private func close(after delay: Duration) {
        self.closeTask?.cancel()
        self.closeTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    /// The comment field changes the height; the top edge stays in place.
    private func fitPanel() {
        guard let panel = self.panel, let content = panel.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let height = content.fittingSize.height
        let frame = panel.frame
        panel.setFrame(NSRect(x: frame.minX, y: frame.maxY - height, width: Self.width, height: height), display: true)
        panel.invalidateShadow()
    }

    private static func systemScreenIsBusy() async -> Bool {
        if NotchContentState.shared.isBottomOverlayPresented || NotchOverlayManager.shared.isAnyNotchVisible { return true }
        guard let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              frontmost != ProcessInfo.processInfo.processIdentifier else { return false }
        return await Task.detached { MeetingDetectionPromptController.isProcessFullScreen(processIdentifier: frontmost) }.value
    }
}

private struct PichiMeetingRatingPromptContent: View {
    let controller: PichiMeetingRatingPromptController
    @ObservedObject var model: PichiMeetingRatingModel
    @Environment(\.theme) private var theme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: self.theme.metrics.corners.lg, style: .continuous)
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
            if self.model.phase == .thanked {
                PichiMeetingRatingThanks()
            } else {
                PichiMeetingRatingQuestion(model: self.model, layout: .stacked, onNotNow: { self.controller.hide() })
                if self.model.rating == nil {
                    Button { self.controller.openRecording() } label: {
                        Text(AppLocalization.text("Open recording"))
                            .font(self.theme.typography.caption)
                            .foregroundStyle(self.theme.palette.secondaryText)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("pichi-meeting-rating-open")
                }
            }
        }
        .padding(self.theme.metrics.spacing.lg)
        .frame(width: PichiMeetingRatingPromptController.width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(self.theme.palette.cardBackground, in: shape)
        .overlay(shape.strokeBorder(self.theme.palette.separator, lineWidth: 1))
        .onHover { self.controller.setHovered($0) }
    }
}
