import SwiftUI

/// Static product illustrations: no live user data, model loading, or recording work.
struct ReleaseFeaturePreview: View {
    let kind: ReleaseHighlightsContent.Preview
    let version: String
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale

    var body: some View {
        Group {
            switch self.kind {
            case .updates:
                VStack(alignment: .leading, spacing: 12) {
                    Label(AppLocalization.text("What’s new"), systemImage: "sparkles")
                        .font(self.theme.typography.bodySmallStrong)
                    HStack(spacing: 8) {
                        self.tile("macwindow", label: "What’s new")
                        self.tile("doc.text.magnifyingglass", label: "Change logs")
                    }
                }
            case .history:
                VStack(alignment: .leading, spacing: 12) {
                    Label(AppLocalization.text("Change logs"), systemImage: "doc.text.magnifyingglass")
                        .font(self.theme.typography.bodySmallStrong)
                    Text(verbatim: "English · Русский")
                        .font(self.theme.typography.captionStrong)
                        .foregroundStyle(self.theme.palette.accentText)
                    Divider()
                    Text(AppLocalization.text("Release Notes"))
                        .font(self.theme.typography.caption)
                }
            case .meeting:
                VStack(alignment: .leading, spacing: 10) {
                    self.model("Microphone", symbol: "mic.slash")
                    self.model("System audio", symbol: "speaker.wave.2")
                }
            case .privacy:
                VStack(alignment: .leading, spacing: 10) {
                    self.model("Application", symbol: "app")
                    Label(String(format: AppLocalization.text("Version %@", locale: self.locale), self.version), systemImage: "info.circle")
                        .font(self.theme.typography.captionStrong)
                }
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

    private func tile(_ symbol: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Image(systemName: symbol).foregroundStyle(self.theme.palette.accentText)
            Text(AppLocalization.text(label)).font(self.theme.typography.captionStrong)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(self.theme.palette.cardBackground, in: RoundedRectangle(cornerRadius: 7))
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
