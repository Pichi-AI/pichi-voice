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

struct MeetingWindowVideoPicker: View {
    @Binding var selected: MeetingVideoWindow?
    let application: MeetingApplicationIdentity?
    @Environment(\.theme) private var theme
    @State private var open = false
    @State private var choices: [MeetingVideoWindow] = []
    @State private var loading = true
    @State private var failure: MeetingWindowMovie.Status?

    var body: some View {
        HStack {
            Toggle("Record window video", isOn: Binding(
                get: { selected != nil || open },
                set: { enabled in
                    if enabled { open = true } else { selected = nil }
                }))
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("meeting.video.optIn")
            if let selected {
                Button { open = true } label: {
                    Text(verbatim: selected.application + " · " + selected.title)
                        .lineLimit(1).truncationMode(.middle)
                }
                .help(selected.title)
                .buttonStyle(.link)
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
        .onChange(of: application) { _, _ in selected = nil; open = false }
        .onReceive(NotificationCenter.default.publisher(for: PrivateProfileService.willConceal)) { _ in
            open = false
            choices = []
            selected = nil
        }
    }
}

@MainActor
final class MeetingWindowVideoIndicator: ObservableObject {
    static let shared = MeetingWindowVideoIndicator()
    @Published private(set) var session: UUID?
    @Published private(set) var status: MeetingWindowMovie.Status = .unavailable
    @Published private(set) var nearLimit = false
    private weak var input: MeetingWindowVideoInput?
    private var pausedSession: UUID?

    func show(session: UUID, status: MeetingWindowMovie.Status, nearLimit: Bool, input: MeetingWindowVideoInput?) {
        self.session = session
        self.status = status
        self.nearLimit = nearLimit
        self.input = input
        if active, pausedSession == session { input?.stop(.paused) }
    }

    var active: Bool { status == .recording || status == .starting || status == .waiting }
    /// The chosen video is not being recorded, and nobody asked it to end.
    var needsAttention: Bool { status != .completed && status != .recording && status != .starting }

    /// Only for the window that the user chose, and only for what it shows at this moment.
    func recordCurrentTitle(session: UUID) {
        guard self.session == session, status == .waiting else { return }
        input?.acceptCurrentTitle()
    }

    func stop(session: UUID) {
        guard self.session == session, active else { return }
        input?.stop(.completed)
    }

    /// Recording pause permanently closes this attempt. A quick pause can arrive before
    /// the worker's first MainActor delivery. A resume never renews screen consent.
    func pause(session: UUID?) {
        guard let session else { return }
        pausedSession = session
        if self.session == session, active { input?.stop(.paused) }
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
                        .accessibilityLabel(Text(verbatim: video.status.message))
                        .accessibilityIdentifier("meeting.video.attention")
                        .help(video.status.message)
                } else if video.active {
                    Button { video.stop(session: session) } label: {
                        Image(systemName: video.needsAttention ? "video.slash.fill" : "video.fill").foregroundStyle(theme.look.destructive)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop window video")
                    .help("Stop window video")
                }
            } else {
                HStack {
                    Label(video.status.message, systemImage: video.active ? "video.fill" : "video.slash")
                    if video.active {
                        if video.nearLimit { Text("Video storage is nearly full.") }
                        Spacer()
                        if video.status == .waiting {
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
