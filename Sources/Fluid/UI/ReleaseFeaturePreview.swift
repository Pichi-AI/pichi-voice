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
