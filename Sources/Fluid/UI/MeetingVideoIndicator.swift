import AppKit
import SwiftUI

/// Whether the recorded meeting gets a video, and why not. Takes no room while there is nothing to say.
struct MeetingVideoIndicator: View {
    @ObservedObject var recorder: MeetingVideoRecorder = .shared
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale

    var body: some View {
        switch self.recorder.status {
        case .off:
            EmptyView()
        case .recording:
            Button { self.recorder.turnOff() } label: { self.icon("video.fill") }
                .buttonStyle(.plain)
                .background(ToolTipsBesideOtherApps())
                .help(AppLocalization.text("Call video is being recorded. Click to turn it off until the end of the meeting. The sound is not affected.", locale: self.locale))
                .accessibilityLabel(AppLocalization.text("Turn off video until the end of the meeting", locale: self.locale))
                .accessibilityValue(AppLocalization.text("Call video is being recorded", locale: self.locale))
                .accessibilityIdentifier("meeting.video.turn-off")
        case let .unavailable(absence):
            self.icon("video.slash.fill")
                .background(ToolTipsBesideOtherApps())
                .help(absence.reason(locale: self.locale))
                .accessibilityLabel(AppLocalization.text("Call video is not being recorded", locale: self.locale))
                .accessibilityValue(absence.reason(locale: self.locale))
                .accessibilityIdentifier("meeting.video.unavailable")
        }
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .font(self.theme.typography.captionStrong)
            .foregroundStyle(self.theme.palette.secondaryText)
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
    }
}

extension MeetingVideoAbsence {
    func reason(locale: Locale) -> String {
        switch self {
        case .protectedMeeting:
            AppLocalization.text("No video: the meeting is encrypted, removes sensitive data or does not save audio.", locale: locale)
        case .noComputerAudio:
            AppLocalization.text("No video: this is an in-room meeting without a call.", locale: locale)
        case .screenAccessDenied:
            AppLocalization.text("No video: Screen Recording is not allowed. Allow it in the meeting settings, and the next recording will have video.", locale: locale)
        case .accessibilityDenied:
            AppLocalization.text("No video: Accessibility access is off. Turn it on in the meeting settings.", locale: locale)
        case .windowNotFound:
            AppLocalization.text("No video yet: the Zoom call window has not been found. The sound is not affected.", locale: locale)
        case .notEnoughSpace:
            AppLocalization.text("No video: the disk is low on space. The sound is not affected.", locale: locale)
        case .failed:
            AppLocalization.text("No video because of an error. The sound is not affected.", locale: locale)
        case .stoppedInSystem:
            AppLocalization.text("Screen recording was stopped in macOS. There is no more video in this meeting. The sound is not affected.", locale: locale)
        case .turnedOff:
            AppLocalization.text("Video is off until the end of the meeting. The sound is not affected.", locale: locale)
        }
    }
}

/// The call's app is the active one during a meeting, and by default a window shows no tooltips then.
private struct ToolTipsBesideOtherApps: NSViewRepresentable {
    private final class Surface: NSView {
        override func viewDidMoveToWindow() { self.window?.allowsToolTipsWhenApplicationIsInactive = true }
        override func hitTest(_: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context _: Context) -> NSView { Surface() }
    func updateNSView(_: NSView, context _: Context) {}
}
