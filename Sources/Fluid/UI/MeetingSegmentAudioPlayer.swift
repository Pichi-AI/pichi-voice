import SwiftUI

/// A compact transport aligned with the transcript row's trailing audio action.
struct MeetingSegmentAudioPlayer: View {
    let playback: MeetingSegmentPlayback
    let isLoading: Bool
    /// Pichi: the bar below a transcript has the width for the slider beside the buttons.
    let isOneLine: Bool
    @ObservedObject private var progress: MeetingPlaybackProgress
    @Environment(\.theme) private var theme
    @State private var isScrubbing = false
    @State private var scrubPosition: Double = 0

    init(playback: MeetingSegmentPlayback, isLoading: Bool, isOneLine: Bool = false) {
        self.playback = playback
        self.isLoading = isLoading
        self.isOneLine = isOneLine
        self.progress = playback.progress
    }

    var body: some View {
        let arrangement = self.isOneLine ? AnyLayout(HStackLayout(spacing: self.theme.metrics.spacing.lg))
            : AnyLayout(VStackLayout(spacing: self.theme.metrics.spacing.sm))
        arrangement {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                FluidGlassControlGroup {
                    HStack(spacing: self.theme.metrics.spacing.sm) {
                        self.action("Back 5 seconds", symbol: "gobackward.5") { self.playback.skip(by: -5) }
                        Button(action: self.playback.togglePause) {
                            Group {
                                if self.isLoading {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: self.progress.isPlaying ? "pause.fill" : "play.fill")
                                }
                            }
                            .frame(width: 16, height: 16)
                        }
                        .fluidAction(size: .icon, quiet: true)
                        .disabled(self.isLoading)
                        .accessibilityLabel(AppLocalization.text(self.progress.isPlaying ? self.names.pause : self.names.play))
                        self.action("Forward 5 seconds", symbol: "goforward.5") { self.playback.skip(by: 5) }
                    }
                }
                Spacer(minLength: self.theme.metrics.spacing.sm)
                Text(self.isLoading ? AppLocalization.text("Loading…") : "\(Self.time(self.isScrubbing ? self.scrubPosition : self.progress.elapsed)) / \(Self.time(self.progress.duration))")
                    .font(self.theme.typography.codeCaption)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .fluidMonospacedDigit()
                    .fixedSize()
                    .accessibilityLabel(AppLocalization.text("Playback time"))
            }
            .fixedSize(horizontal: self.isOneLine, vertical: false)
            Slider(
                value: Binding(
                    get: { self.isScrubbing ? self.scrubPosition : self.progress.elapsed },
                    set: { value in
                        self.scrubPosition = value
                        // Keyboard and accessibility changes do not always begin a drag.
                        if !self.isScrubbing { self.playback.seek(to: value) }
                    }
                ),
                in: 0...max(self.progress.duration, 0.01),
                onEditingChanged: { editing in
                    if editing {
                        self.scrubPosition = self.progress.elapsed
                        self.isScrubbing = true
                    } else {
                        self.isScrubbing = false
                        self.playback.seek(to: self.scrubPosition)
                    }
                }
            )
            .fluidSlider()
            .disabled(self.isLoading || self.progress.duration <= 0)
            .accessibilityLabel(AppLocalization.text(self.names.position))
            .accessibilityValue(Self.time(self.isScrubbing ? self.scrubPosition : self.progress.elapsed))
        }
        .padding(.vertical, self.theme.metrics.spacing.sm)
        .frame(maxWidth: .infinity)
    }

    private func action(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .fluidAction(size: .icon, quiet: true)
            .disabled(self.isLoading)
            .help(AppLocalization.text(title))
            .accessibilityLabel(AppLocalization.text(title))
    }

    /// The same player moves over one paragraph or over the whole recording.
    private var names: (play: String, pause: String, position: String) {
        self.playback.isWholeRecording
            ? ("Play recording", "Pause playback", "Recording position")
            : ("Play audio chunk", "Pause audio chunk", "Audio chunk position")
    }

    private static func time(_ seconds: Double) -> String {
        let value = Int(max(0, seconds.isFinite ? seconds : 0))
        guard value >= 3600 else { return String(format: "%d:%02d", value / 60, value % 60) }
        return String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
    }
}
