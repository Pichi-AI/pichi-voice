import SwiftUI

/// Static product illustrations: no live user data, model loading, or recording work.
struct ReleaseFeaturePreview: View {
    let kind: ReleaseHighlightsContent.Preview
    let content: ReleaseHighlightsContent
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale

    var body: some View {
        Group {
            switch self.kind {
            case .updates:
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(AppLocalization.text("Help", locale: self.locale), systemImage: "questionmark.circle")
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                    }
                    .font(self.theme.typography.bodySmallStrong)
                    Divider()
                    Label(AppLocalization.text("Documentation", locale: self.locale), systemImage: "book")
                        .foregroundStyle(self.theme.palette.secondaryText)
                    Label(AppLocalization.text("What’s new", locale: self.locale), systemImage: "gift")
                        .padding(.vertical, 5)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(self.theme.palette.cardBackground, in: RoundedRectangle(cornerRadius: 6))
                }
                .font(self.theme.typography.captionStrong)
            case .history:
                VStack(alignment: .leading, spacing: 7) {
                    Text(AppLocalization.text("Change logs", locale: self.locale))
                        .font(self.theme.typography.bodySmallStrong)
                    Text(verbatim: "English · Русский")
                        .font(self.theme.typography.captionStrong)
                        .foregroundStyle(self.theme.palette.accentText)
                    Divider()
                    ForEach(self.content.features(for: self.locale).prefix(2)) { feature in
                        Text(verbatim: "•  " + String(feature.title.characters))
                            .font(self.theme.typography.caption)
                    }
                }
            case .meeting:
                VStack(alignment: .leading, spacing: 10) {
                    self.model("Microphone", symbol: "mic.slash")
                    self.model("System audio", symbol: "speaker.wave.2")
                }
            case .privacy:
                VStack(alignment: .leading, spacing: 10) {
                    self.model("Application", symbol: "app")
                    Label(String(format: AppLocalization.text("Version %@", locale: self.locale), self.content.displayVersion), systemImage: "info.circle")
                        .font(self.theme.typography.captionStrong)
                }
            case .liveTranscript: self.liveTranscript
            case .savedRecording: self.savedRecording
            case .callDetection: self.callDetection
            case .meetingList, .transcriptPages, .browserCalls, .meetingSearch, .meetingNotes, .calendarNames, .closedWindow, .correctedText,
                 .wordPlayback, .savedCorrection, .agentAccess:
                PichiReleaseFeaturePreview(kind: self.kind)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(self.theme.palette.elevatedCardBackground)
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(self.theme.palette.cardBorder, lineWidth: 1)
        }
        .foregroundStyle(self.theme.palette.primaryText)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// A meeting whose live transcript keeps going while the recording continues.
    private var liveTranscript: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Circle().fill(self.theme.palette.warning).frame(width: 7, height: 7)
                Text(self.text("Live transcript")).font(.fluidSystem(size: 11, weight: .semibold))
                Spacer(minLength: 0)
                Text(verbatim: "48:12").font(.fluidSystem(size: 9, design: .monospaced))
                    .foregroundStyle(self.theme.palette.secondaryText)
            }
            self.line("A", "Let’s go over the plan for the week.")
            self.line("M", "I’ll share the numbers first.")
            Label(self.text("Recording continues"), systemImage: "record.circle")
                .font(.fluidSystem(size: 9, weight: .semibold))
                .foregroundStyle(self.theme.palette.accentText)
                .padding(.vertical, 4).padding(.horizontal, 8)
                .background(self.theme.palette.cardBackground, in: Capsule())
        }
    }

    /// A finished meeting whose text was recovered from the saved audio.
    private var savedRecording: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                self.symbol("waveform")
                VStack(alignment: .leading, spacing: 2) {
                    Text(self.text("Team sync")).font(.fluidSystem(size: 11, weight: .semibold))
                    Text(self.text("Recording saved")).font(.fluidSystem(size: 9))
                        .foregroundStyle(self.theme.palette.secondaryText)
                }
                Spacer(minLength: 0)
                Image(systemName: "checkmark.circle.fill").foregroundStyle(self.theme.palette.success)
            }
            Divider()
            Label(self.text("Transcribed from saved audio"), systemImage: "text.badge.checkmark")
                .font(.fluidSystem(size: 10, weight: .medium))
                .foregroundStyle(self.theme.palette.accentText)
        }
    }

    /// The suggestion to record that appears when a call starts.
    private var callDetection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                self.symbol("video.fill")
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "Google Meet").font(.fluidSystem(size: 11, weight: .semibold))
                    Text(self.text("Record this call?")).font(.fluidSystem(size: 10))
                        .foregroundStyle(self.theme.palette.secondaryText)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 6) {
                Text(self.text("Record"))
                    .foregroundStyle(self.theme.palette.accentForeground)
                    .padding(.vertical, 4).padding(.horizontal, 10)
                    .background(self.theme.palette.accent, in: Capsule())
                Text(self.text("Not now"))
                    .padding(.vertical, 4).padding(.horizontal, 10)
                    .background(self.theme.palette.cardBackground, in: Capsule())
            }
            .font(.fluidSystem(size: 9, weight: .semibold))
        }
    }

    private func text(_ key: String) -> String {
        AppLocalization.text(key, locale: self.locale)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.fluidSystem(size: 11)).foregroundStyle(self.theme.palette.accentText)
            .frame(width: 23, height: 23)
            .background(self.theme.palette.cardBackground, in: RoundedRectangle(cornerRadius: 6))
    }

    private func line(_ initial: String, _ key: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Circle().fill(self.theme.palette.accent.opacity(0.18))
                .frame(width: 19, height: 19)
                .overlay(Text(verbatim: initial).font(.fluidSystem(size: 9, weight: .medium))
                    .foregroundStyle(self.theme.palette.accentText))
            Text(self.text(key)).font(.fluidSystem(size: 10))
        }
    }

    private func model(_ name: String, symbol: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.fluidSystem(size: 11)).foregroundStyle(self.theme.palette.accentText)
                .frame(width: 23, height: 23)
                .background(self.theme.palette.cardBackground, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(self.theme.palette.accent.opacity(0.1), lineWidth: 1))
            Text(AppLocalization.text(name)).font(.fluidSystem(size: 10, weight: .medium))
            Spacer(minLength: 0)
        }
    }
}
