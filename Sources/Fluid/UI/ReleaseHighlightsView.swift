import SwiftUI

struct ReleaseHighlightsView: View {
    let canExplore: Bool
    let content: ReleaseHighlightsContent
    /// The room the window under the sheet has; nil keeps the sheet at its own size.
    var limit: CGSize?
    let onClose: (ReleaseHighlightsContent.Destination?) -> Void
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale

    var body: some View {
        PichiFittedSheet(limit: self.limit) { illustrated, scrolls in self.page(illustrated: illustrated, scrolls: scrolls) }
            .background(self.theme.palette.contentBackground)
            .onExitCommand { self.onClose(nil) }
    }

    private func page(illustrated: Bool, scrolls: Bool) -> some View {
        VStack(alignment: .leading, spacing: 28) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(AppBrand.format("FLUIDVOICE %@", self.content.displayVersion))
                        .font(self.theme.typography.captionStrong)
                        .tracking(2)
                        .foregroundStyle(self.theme.palette.secondaryText)
                    Text("What’s new in this release")
                        .font(.fluidSystem(size: 30, weight: .semibold, role: .title))
                        .foregroundStyle(self.theme.palette.primaryText)
                        .accessibilityAddTraits(.isHeader)
                    if let subtitle = self.content.subtitle(for: self.locale) {
                        Text(subtitle)
                            .font(self.theme.typography.body)
                            .foregroundStyle(self.theme.palette.secondaryText)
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
            PichiScrollIfNeeded(scrolls: scrolls, spacing: 28) {
                HStack(alignment: .top, spacing: 18) {
                    ForEach(self.content.features(for: self.locale)) { feature in
                        self.feature(feature, illustrated: illustrated)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Text(AppLocalization.text("Always here in Help → What’s new."))
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.tertiaryText)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(30)
        .frame(width: min(800, self.limit?.width ?? 800))
    }

    private func feature(_ feature: ReleaseHighlightsContent.Feature, illustrated: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if illustrated, let preview = feature.preview {
                ReleaseFeaturePreview(kind: preview, content: self.content)
                    .frame(height: 156)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
                    .padding(.bottom, 20)
            }
            if !feature.eyebrow.isEmpty {
                Text(AppLocalization.text(feature.eyebrow))
                    .font(.fluidSystem(size: 9, weight: .semibold))
                    .tracking(1)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .padding(.bottom, 8)
            }
            if !feature.title.characters.isEmpty {
                Text(feature.title)
                    .font(.fluidSystem(size: 17, weight: .semibold, role: .title))
                    .foregroundStyle(self.theme.palette.primaryText)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 10)
            }
            Text(feature.detail)
                .font(self.theme.typography.bodySmall)
                .foregroundStyle(self.theme.palette.secondaryText)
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
