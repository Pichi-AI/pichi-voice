import AVKit
import Combine
import SwiftUI

extension MeetingWindowMovie.Status {
    var message: String {
        switch self {
        case .starting: AppLocalization.text("Starting video…")
        case .recording: AppLocalization.text("Recording video")
        case .waiting: AppLocalization.text("Video is on hold: the chosen window is hidden or shows something else.")
        case .completed: AppLocalization.text("Video saved")
        case .windowChanged: AppLocalization.text("Video stopped because the selected source changed or became unavailable.")
        case .permission: AppLocalization.text("Video needs Screen Recording access in System Settings.")
        case .storage: AppLocalization.text("Video stopped to leave space for audio.")
        case .limitReached: AppLocalization.text("Video limit reached. Audio and transcription can continue.")
        case .storageUnavailable: AppLocalization.text("Could not check video storage. Try again.")
        case .restricted: AppLocalization.text("Video is unavailable for this recording.")
        case .profile: AppLocalization.text("Video stopped because the profile changed.")
        case .codec: AppLocalization.text("The video encoder stopped. Earlier frames may be available.")
        case .interrupted: AppLocalization.text("Video was interrupted. Showing the recovered part.")
        case .paused: AppLocalization.text("Video ended when recording was paused.")
        case .unavailable: AppLocalization.text("Video is unavailable.")
        }
    }
}

extension MeetingVideoWindow {
    var sourceLabel: String {
        switch screenTarget {
        case .region:
            guard let sourceRect else { return AppLocalization.text("Selected area") }
            return AppLocalization.text("Selected area") + " · \(Int(sourceRect.width)) × \(Int(sourceRect.height))"
        case .display: return AppLocalization.text("Display") + " · " + title
        case .application: return application + " · " + AppLocalization.text("One application")
        case .window, nil: return application + " · " + title
        }
    }
}

struct MeetingWindowVideoPicker: View {
    @Binding var selected: MeetingVideoWindow?
    @Binding var recordsCallWindow: Bool?
    let application: MeetingApplicationIdentity?
    @ObservedObject var settings: SettingsStore = .shared
    @Environment(\.theme) private var theme
    @State private var open = false
    @State private var choices: [MeetingVideoWindow] = []
    @State private var loading = true
    @State private var failure: MeetingWindowMovie.Status?

    private var canFindCall: Bool { MeetingCallVideoText.canFindWindow(of: application) }
    private var recordsCall: Bool { canFindCall && (recordsCallWindow ?? settings.nextMeetingHasVideo) }

    var body: some View {
        HStack {
            Toggle("Record video", isOn: Binding(
                get: { selected != nil || recordsCall || open },
                set: { enabled in
                    if !enabled {
                        selected = nil
                        recordsCallWindow = false
                    } else if canFindCall {
                        recordsCallWindow = true
                    } else {
                        open = true
                    }
                }))
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("meeting.video.optIn")
            if selected != nil || recordsCall {
                let source = selected?.sourceLabel ?? MeetingCallVideoText.source
                Button { open = true } label: {
                    Text(verbatim: source).lineLimit(1).truncationMode(.middle)
                }
                .help(source)
                .buttonStyle(.link)
                .accessibilityIdentifier("meeting.video.source")
            }
        }
        .popover(isPresented: $open) {
            VStack(alignment: .leading, spacing: theme.metrics.spacing.md) {
                Text("Choose one window").font(theme.typography.bodyStrong)
                Text("Video is on hold while this window shows another tab or page, and ends if it closes. Audio continues.")
                    .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if let failure {
                    FluidWarningLabel(failure.message)
                } else if !loading {
                    if choices.isEmpty {
                        Text("No visible windows with a title.")
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: theme.metrics.spacing.sm) {
                                ForEach(choices, id: \.id) { window in
                                    Button {
                                        selected = window
                                        open = false
                                    } label: {
                                        Text(verbatim: window.application + " · " + window.title + " (#\(window.id))")
                                            .multilineTextAlignment(.leading)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                        .frame(maxHeight: 220)
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
                Button("Cancel") { open = false }.keyboardShortcut(.cancelAction)
            }
            .padding()
            .frame(width: 350)
            .task(id: application) {
                choices = []
                loading = true
                failure = nil
                do {
                    let result = try await MeetingWindowScreenSource.choices(for: application, profile: PrivateProfileStorage.current)
                    if !Task.isCancelled {
                        choices = result
                        loading = false
                    }
                } catch {
                    if !Task.isCancelled { failure = error as? MeetingWindowMovie.Status ?? .unavailable }
                }
            }
            .onDisappear { choices = [] }
        }
        .onChange(of: application) { _, _ in
            if selected?.screenSelection == nil { selected = nil }
            open = false
        }
        .onReceive(NotificationCenter.default.publisher(for: PrivateProfileService.willConceal)) { _ in
            open = false
            choices = []
            selected = nil
        }
    }
}

private nonisolated extension MeetingWindowMovie.Status {
    var isActive: Bool { self == .recording || self == .starting || self == .waiting }
}

@MainActor
final class MeetingWindowVideoIndicator: ObservableObject {
    static let shared = MeetingWindowVideoIndicator()
    @Published private(set) var session: UUID?
    @Published private(set) var status: MeetingWindowMovie.Status = .unavailable
    @Published private(set) var nearLimit = false
    /// Why the automatic call video has no picture. Nil for a source chosen by hand.
    @Published private(set) var reason: MeetingCallVideoReason?
    private weak var input: MeetingWindowVideoInput?
    private weak var callWindow: MeetingCallWindowVideoSource?
    private var pausedSession: UUID?
    private var heldSession: UUID?
    private var previousSession: UUID?

    func show(session: UUID, status: MeetingWindowMovie.Status, nearLimit: Bool, input: MeetingWindowVideoInput?,
              reason: MeetingCallVideoReason? = nil, callWindow: MeetingCallWindowVideoSource? = nil) {
        // A video that closed late reports its end after the next recording has begun. That recording keeps its place.
        guard session != previousSession || status.isActive else { return }
        if self.session != session { previousSession = self.session }
        if self.session != session || callWindow == nil { self.reason = reason }
        self.session = session
        self.status = status
        self.nearLimit = nearLimit
        self.input = input
        if let callWindow, callWindow !== self.callWindow { callWindow.setPaused(heldSession == session) }
        self.callWindow = callWindow
        explain(session: session)
        if active, callWindow == nil, pausedSession == session { input?.stop(.paused) }
    }

    func explain(session: UUID) {
        guard self.session == session, reason != .turnedOff, let news = callWindow?.reason, news != reason else { return }
        reason = news
    }

    var message: String {
        switch status {
        case .waiting, .unavailable, .restricted, .windowChanged: reason?.message ?? status.message
        case .completed where reason == .turnedOff: MeetingCallVideoReason.turnedOff.message
        default: status.message
        }
    }

    var active: Bool { status.isActive }
    /// The video is not being recorded, or the user turned off the automatic one and the meeting goes on.
    var needsAttention: Bool {
        status == .completed ? reason == .turnedOff : status != .recording && status != .starting
    }

    var offersCurrentTitle: Bool { status == .waiting && callWindow == nil }

    /// Only for the window that the user chose, and only for what it shows at this moment.
    func recordCurrentTitle(session: UUID) {
        guard self.session == session, offersCurrentTitle else { return }
        input?.acceptCurrentTitle()
    }

    func stop(session: UUID) {
        guard self.session == session, active else { return }
        if callWindow != nil { reason = .turnedOff }
        input?.stop(.completed)
    }

    func setPaused(_ paused: Bool, session: UUID?) {
        if paused { pause(session: session) } else { resume(session: session) }
    }

    /// Recording pause permanently closes an attempt with a source chosen by hand. A quick pause can arrive before
    /// the worker's first MainActor delivery. A resume never renews screen consent.
    /// The automatic call window only holds its last picture: the consent covers the whole meeting.
    func pause(session: UUID?) {
        guard let session else { return }
        pausedSession = session
        heldSession = session
        guard self.session == session else { return }
        if let callWindow { callWindow.setPaused(true) } else if active { input?.stop(.paused) }
    }

    private func resume(session: UUID?) {
        guard let session, heldSession == session else { return }
        heldSession = nil
        if self.session == session { callWindow?.setPaused(false) }
    }
}

struct MeetingWindowVideoStatusView: View {
    let session: UUID
    var compact = false
    @ObservedObject private var video = MeetingWindowVideoIndicator.shared
    @Environment(\.theme) private var theme

    var body: some View {
        if video.session == session {
            if compact {
                if video.needsAttention, !video.active {
                    Image(systemName: "video.slash")
                        .foregroundStyle(theme.look.secondaryText)
                        .background(ToolTipsBesideOtherApps())
                        .accessibilityLabel(Text(verbatim: video.message))
                        .accessibilityIdentifier("meeting.video.attention")
                        .help(video.message)
                } else if video.active {
                    Button { video.stop(session: session) } label: {
                        Image(systemName: video.needsAttention ? "video.slash.fill" : "video.fill").foregroundStyle(theme.look.destructive)
                    }
                    .buttonStyle(.plain)
                    .background(ToolTipsBesideOtherApps())
                    .accessibilityLabel("Stop window video")
                    .accessibilityValue(Text(verbatim: video.message))
                    .accessibilityIdentifier("meeting.video.compactStop")
                    .help(compactHelp)
                }
            } else {
                HStack {
                    Label(video.message, systemImage: video.active ? "video.fill" : "video.slash")
                    if video.active {
                        if video.nearLimit { Text("Video storage is nearly full.") }
                        Spacer()
                        if video.offersCurrentTitle {
                            Button("Record what it shows now") { video.recordCurrentTitle(session: session) }
                                .fluidAction()
                                .accessibilityIdentifier("meeting.video.acceptTitle")
                        }
                        Button("Stop window video") { video.stop(session: session) }
                            .fluidAction()
                            .accessibilityIdentifier("meeting.video.stop")
                    }
                }
                .font(theme.typography.caption)
            }
        }
    }

    private var compactHelp: String {
        guard video.needsAttention else { return AppLocalization.text("Stop window video") }
        return video.message + " " + AppLocalization.text("Click to turn off video until the end of the meeting.")
    }
}

extension MeetingCallVideoReason {
    var message: String {
        switch self {
        case .protectedMeeting:
            AppLocalization.text("No video: the meeting is encrypted, hides saved voices or sensitive data, or does not save audio.")
        case .unsupportedApplication:
            AppLocalization.text("No video: the call window of this app cannot be found automatically. You can choose a window before the next recording.")
        case .windowNotFound:
            AppLocalization.format(
                "No video yet: the call window has not been found. It is found in apps: %@. In a browser, only in Chrome: %@. The sound is not affected.",
                MeetingCallVideoText.applications,
                MeetingCallVideoText.pages
            )
        case .windowHidden:
            AppLocalization.text("Video is on hold: the call window has no picture yet. It may be minimized. The sound is not affected.")
        case .starting:
            MeetingWindowMovie.Status.starting.message
        case .paused:
            AppLocalization.text("Video is on hold while the recording is paused.")
        case .accessibilityDenied:
            AppLocalization.text("No video: Accessibility access is off. Turn it on in System Settings.")
        case .failed:
            AppLocalization.text("No video because of an error. The sound is not affected.")
        case .stoppedInSystem:
            AppLocalization.text("Screen recording was stopped in macOS. There is no more video in this meeting. The sound is not affected.")
        case .turnedOff:
            AppLocalization.text("Video is off until the end of the meeting. The sound is not affected.")
        }
    }
}

/// The call's app is the active one during a meeting, and by default a window shows no tooltips then.
struct ToolTipsBesideOtherApps: NSViewRepresentable {
    private final class Surface: NSView {
        override func viewDidMoveToWindow() { self.window?.allowsToolTipsWhenApplicationIsInactive = true }
        override func hitTest(_: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context _: Context) -> NSView { Surface() }
    func updateNSView(_: NSView, context _: Context) {}
}

/// Only a display surface. The existing transcript transport owns playback, scrubbing,
/// voice selection, audio interruptions and the private-profile reading lease.
struct MeetingWindowVideoSurface: NSViewRepresentable {
    let player: AVPlayer
    var showsControls = false

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = self.showsControls ? .inline : .none
        view.videoGravity = .resizeAspect
        view.allowsPictureInPicturePlayback = false
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) { view.player = player }
    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player = nil }
}
