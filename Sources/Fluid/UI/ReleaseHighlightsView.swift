import SwiftUI

struct ReleaseHighlightsView: View {
    let canExplore: Bool
    let showsIllustrations: Bool
    let content: ReleaseHighlightsContent
    let onClose: (ReleaseHighlightsContent.Destination?) -> Void
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(AppBrand.format("FLUIDVOICE %@", self.content.displayVersion))
                        .font(self.theme.typography.captionStrong)
                        .tracking(2)
                        .foregroundStyle(self.theme.look.secondaryText)
                    Text("What’s new in this release")
                        .font(.fluidSystem(size: 30, weight: .semibold, role: .title))
                        .foregroundStyle(self.theme.look.text)
                        .accessibilityAddTraits(.isHeader)
                    if let subtitle = self.content.subtitle(for: self.locale) {
                        Text(subtitle)
                            .font(self.theme.typography.body)
                            .foregroundStyle(self.theme.look.secondaryText)
                    }
                }
                Spacer()
                Button { self.onClose(nil) } label: {
                    Image(systemName: "xmark")
                }
                .fluidGlassAction(circular: true, quiet: true)
                .accessibilityLabel(AppLocalization.text("Close what’s new"))
                .help(AppLocalization.text("Close (Esc)"))
            }
            HStack(alignment: .top, spacing: 18) {
                ForEach(self.content.features(for: self.locale)) { feature in
                    self.feature(feature)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Text(AppLocalization.text("Always here in Help → What’s new."))
                .font(self.theme.typography.caption)
                .foregroundStyle(self.theme.look.tertiaryText)
                .frame(maxWidth: .infinity)
        }
        .padding(self.theme.metrics.spacing.xl)
        .frame(width: AppTheme.Look.releaseHighlightsWidth)
        .background(self.theme.look.sheet)
        .onExitCommand { self.onClose(nil) }
    }

    private func feature(_ feature: ReleaseHighlightsContent.Feature) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if self.showsIllustrations, let preview = feature.preview {
                ReleaseFeaturePreview(kind: preview, content: self.content)
                    .frame(height: AppTheme.Look.releaseIllustrationHeight)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: self.theme.metrics.corners.md))
                    .accessibilityHidden(true)
                    .padding(.bottom, self.theme.metrics.spacing.xl)
            }
            if !feature.eyebrow.isEmpty {
                Text(AppLocalization.text(feature.eyebrow))
                    .font(.fluidSystem(size: 9, weight: .semibold))
                    .tracking(1)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .padding(.bottom, 8)
            }
            if !feature.title.characters.isEmpty {
                Text(feature.title)
                    .font(.fluidSystem(size: 17, weight: .semibold, role: .title))
                    .foregroundStyle(self.theme.look.text)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 10)
            }
            Text(feature.detail)
                .font(self.theme.typography.bodySmall)
                .foregroundStyle(self.theme.look.secondaryText)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 68, alignment: .topLeading)
            Spacer(minLength: 18)
            if let destination = feature.destination, !feature.action.isEmpty {
                FluidGlassControlGroup {
                    Button(AppLocalization.text(feature.action), systemImage: "arrow.right") { self.onClose(destination) }
                        .fluidGlassAction(prominent: true)
                        .disabled(!self.canExplore)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}
