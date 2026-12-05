import SwiftUI

struct ReleaseHighlightsView: View {
    let canExplore: Bool
    let content: ReleaseHighlightsContent
    let onClose: (SidebarItem?) -> Void
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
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
                }
                Spacer()
                Button { self.onClose(nil) } label: {
                    Image(systemName: "xmark")
                }
                .fluidGlassAction(circular: true, quiet: true)
                .accessibilityLabel(AppLocalization.text("Close what’s new"))
                .help(AppLocalization.text("Close (Esc)"))
            }

            ViewThatFits(in: .vertical) {
                self.notes.fixedSize(horizontal: false, vertical: true)
                ScrollView { self.notes }
            }
            .frame(maxHeight: 330)

            FluidGlassControlGroup {
                Button(AppLocalization.text("Change logs"), systemImage: "doc.text.magnifyingglass") { self.onClose(.changelog) }
                    .fluidGlassAction(prominent: true)
                    .disabled(!self.canExplore)
            }
        }
        .padding(30)
        .frame(width: 660)
        .fixedSize(horizontal: false, vertical: true)
        .background(self.theme.palette.contentBackground)
        .onExitCommand { self.onClose(nil) }
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
            ForEach(Array(self.content.notes(for: self.locale).enumerated()), id: \.offset) { _, block in
                ChangelogNoteBlock(block: block, theme: self.theme)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
