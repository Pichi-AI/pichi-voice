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
                FluidCloseButton(title: "Close what’s new") { self.onClose(nil) }
                    .help(AppLocalization.text("Close (Esc)"))
            }
            ViewThatFits(in: .vertical) {
                self.details.fixedSize(horizontal: false, vertical: true)
                ScrollView { self.details }
            }
        }
        .padding(self.theme.metrics.spacing.xl)
        .frame(idealWidth: AppTheme.Look.releaseHighlightsWidth, maxWidth: AppTheme.Look.releaseHighlightsWidth)
    }

    private var details: some View {
        HStack(alignment: .top, spacing: self.theme.metrics.spacing.lg) {
            ForEach(self.content.features(for: self.locale)) { feature in
                self.feature(feature)
            }
        }
        .frame(maxWidth: .infinity)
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
                        .fluidAction()
                        .disabled(!self.canExplore)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}
